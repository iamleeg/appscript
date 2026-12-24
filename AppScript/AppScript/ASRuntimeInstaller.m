// SPDX-License-Identifier: AGPL-3.0-or-later
//
// ASRuntimeInstaller.m — Registers parsed AppScript class definitions with the Objective-C runtime
// Copyright (C) 2026 Graham Lee
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as published
// by the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
// GNU Affero General Public License for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with this program. If not, see <https://www.gnu.org/licenses/>.

#import <AppScript/ASRuntimeInstaller.h>
#import <AppScript/ASClassDefinitionNode.h>
#import <AppScript/ASCategoryDefinitionNode.h>
#import <AppScript/ASMethodNode.h>
#import <AppScript/ASPropertyNode.h>
#import <AppScript/ASInterpreter.h>
#import <AppScript/ASBoxer.h>
#import <AppScript/ASOutObject.h>
#import <AppScript/ASNull.h>

#import <objc/runtime.h>
#import <objc/message.h>
#ifdef __APPLE__
#import <os/lock.h>
#else
#import <pthread.h>
#endif
#if __has_include(<objc/objc-arc.h>)
#import <objc/objc-arc.h>   // GNUstep's libobjc2 declares the ARC entry points here.
#else
// Apple's SDK doesn't declare the ARC runtime entry points in a public header, but libobjc
// exports them (they are the interface the compiler itself calls).
OBJC_EXPORT id _Nullable objc_retain(id _Nullable value);
OBJC_EXPORT id _Nullable objc_autorelease(id _Nullable value);
#endif

// ---------------------------------------------------------------------------
// Error domain constant
// ---------------------------------------------------------------------------

NSString * const ASRuntimeInstallerErrorDomain = @"ASRuntimeInstallerErrorDomain";

// ---------------------------------------------------------------------------
// ASWeakPropertyBox — wraps a __weak reference for use with associated objects.
// Stored with OBJC_ASSOCIATION_RETAIN_NONATOMIC so the box is owned; the
// __weak ivar inside is zeroed by ARC when the referent is deallocated.
// ---------------------------------------------------------------------------

@interface ASWeakPropertyBox : NSObject
@property (nonatomic, weak) id value;
@end

@implementation ASWeakPropertyBox
@end

// ---------------------------------------------------------------------------
// Associated-object keys
// ---------------------------------------------------------------------------

// Key for the per-class NSDictionary<NSString *, ASMethodNode *> mapping selector string → method node.
static char ASMethodMapKey;

// Key for the per-class NSString → script path, so forwardInvocation: can report errors correctly.
static char ASScriptPathKey;

// Key for the per-class ASInterpreter reference.
static char ASInterpreterKey;

// Key for the per-class cached NSMethodSignature table (selector string -> NSMethodSignature).
static char ASMethodSigCacheKey;

#ifdef __APPLE__
static os_unfair_lock ASMethodSigCacheLock = OS_UNFAIR_LOCK_INIT;
static os_unfair_lock ASProtocolListCacheLock = OS_UNFAIR_LOCK_INIT;
#else
static pthread_mutex_t ASMethodSigCacheLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t ASProtocolListCacheLock = PTHREAD_MUTEX_INITIALIZER;
#endif

static inline void ASLockSigCache(void) {
#ifdef __APPLE__
    os_unfair_lock_lock(&ASMethodSigCacheLock);
#else
    pthread_mutex_lock(&ASMethodSigCacheLock);
#endif
}

static inline void ASUnlockSigCache(void) {
#ifdef __APPLE__
    os_unfair_lock_unlock(&ASMethodSigCacheLock);
#else
    pthread_mutex_unlock(&ASMethodSigCacheLock);
#endif
}

static inline void ASLockProtocolCache(void) {
#ifdef __APPLE__
    os_unfair_lock_lock(&ASProtocolListCacheLock);
#else
    pthread_mutex_lock(&ASProtocolListCacheLock);
#endif
}

static inline void ASUnlockProtocolCache(void) {
#ifdef __APPLE__
    os_unfair_lock_unlock(&ASProtocolListCacheLock);
#else
    pthread_mutex_unlock(&ASProtocolListCacheLock);
#endif
}

// ---------------------------------------------------------------------------
// Global property-key store
// Guarded by ASPropertyKeysQueue for writes; safe to read after installation.
// ---------------------------------------------------------------------------

static dispatch_queue_t ASPropertyKeysQueue;
// Maps "ClassName.propertyName" → NSString key object (used as pointer key for associated objects).
static NSMutableDictionary<NSString *, NSString *> *ASPropertyKeys;

// ---------------------------------------------------------------------------
// Global registry of AppScript-installed classes.
// Guarded by ASRegisteredClassesQueue for all accesses.
// ---------------------------------------------------------------------------

static dispatch_queue_t ASRegisteredClassesQueue;
static NSMutableArray<NSValue *> *ASRegisteredClassValues; // NSValue wrapping Class

// ---------------------------------------------------------------------------
// Helper: build an ObjC type encoding for a method returning id with N id params.
// Result is like "@@:" (0 params), "@@:@" (1 param), "@@:@@" (2 params), etc.
//
// Returns a pointer to a static C string (safe to use with runtime APIs).
// Supports 0–16 parameters; asserts on larger counts.
// ---------------------------------------------------------------------------

static const char * const ASTypeEncodings[] = {
    "@@:",          // 0 params
    "@@:@",         // 1 param
    "@@:@@",        // 2 params
    "@@:@@@",       // 3 params
    "@@:@@@@",      // 4 params
    "@@:@@@@@",     // 5 params
    "@@:@@@@@@",    // 6 params
    "@@:@@@@@@@",   // 7 params
    "@@:@@@@@@@@",  // 8 params
    "@@:@@@@@@@@@", // 9 params
    "@@:@@@@@@@@@@",            // 10 params
    "@@:@@@@@@@@@@@",           // 11 params
    "@@:@@@@@@@@@@@@",          // 12 params
    "@@:@@@@@@@@@@@@@",         // 13 params
    "@@:@@@@@@@@@@@@@@",        // 14 params
    "@@:@@@@@@@@@@@@@@@",       // 15 params
    "@@:@@@@@@@@@@@@@@@@",      // 16 params
};

static const char *ASTypeEncodingForParamCount(NSUInteger paramCount) {
    NSCAssert(paramCount <= 16, @"ASRuntimeInstaller: methods with more than 16 parameters are not supported");
    return ASTypeEncodings[paramCount];
}

// ---------------------------------------------------------------------------
// forwardInvocation: IMP — shared by all AppScript-installed classes.
// Looks up the method node from the per-class map, boxes arguments, calls
// the interpreter, then unboxes the return value back into the invocation.
// ---------------------------------------------------------------------------

/// Walk the class hierarchy from `startClass` upward to find the class whose associated
/// ASMethodMapKey contains an entry for `selectorString`. Returns Nil if not found.
static Class ASFindMethodMapClassForSelector(Class startClass, NSString *selectorString) {
    Class cls = startClass;
    while (cls != Nil) {
        NSDictionary<NSString *, ASMethodNode *> *map = objc_getAssociatedObject(cls, &ASMethodMapKey);
        if (map[selectorString] != nil) {
            return cls;
        }
        cls = class_getSuperclass(cls);
    }
    return Nil;
}

/// Walk the class hierarchy from `startClass` upward to find the first class that has
/// an AppScript method map installed (i.e., the class where our forwarding overrides live).
/// Returns Nil if not found. Used to determine the correct super_class for objc_msgSendSuper
/// fallbacks, so that we don't recurse back into our own override.
static Class ASFindLowestInstalledOverrideClass(Class startClass) {
    Class cls = startClass;
    while (cls != Nil) {
        if (objc_getAssociatedObject(cls, &ASMethodMapKey) != nil) {
            return cls;
        }
        cls = class_getSuperclass(cls);
    }
    return Nil;
}

/// Raises ASErrorCodeValueConversionFailed for an AppScript method whose result cannot be
/// converted to its declared C return type, located at the method's declaration.
static void ASRaiseReturnValueConversionFailure(id _Nullable result,
                                                const char *returnType,
                                                Class methodClass,
                                                NSString *selectorString,
                                                BOOL isClassMethod,
                                                NSString * _Nullable scriptPath,
                                                ASMethodNode *methodNode) __attribute__((noreturn));
static void ASRaiseReturnValueConversionFailure(id _Nullable result,
                                                const char *returnType,
                                                Class methodClass,
                                                NSString *selectorString,
                                                BOOL isClassMethod,
                                                NSString * _Nullable scriptPath,
                                                ASMethodNode *methodNode) {
    id resultObject = [result isKindOfClass:[ASNull class]] ? nil : result;
    ASRaiseRuntimeError([NSString stringWithFormat:
                         @"Cannot convert the return value of %c[%@ %@] from %@ to %@",
                         isClassMethod ? '+' : '-',
                         NSStringFromClass(methodClass), selectorString,
                         resultObject ? NSStringFromClass([resultObject class]) : @"nil",
                         [ASBoxer displayNameForTypeEncoding:returnType]],
                        ASErrorCodeValueConversionFailed,
                        scriptPath ?: @"<unknown>",
                        methodNode.lineNumber);
}

static void ASRaiseOutParameterConversionFailure(id _Nullable outObject,
                                                 NSString *pointeeTypeEncoding,
                                                 NSUInteger argumentIndex,
                                                 Class methodClass,
                                                 NSString *selectorString,
                                                 BOOL isClassMethod,
                                                 NSString * _Nullable scriptPath,
                                                 ASMethodNode *methodNode) __attribute__((noreturn));
static void ASRaiseOutParameterConversionFailure(id _Nullable outObject,
                                                 NSString *pointeeTypeEncoding,
                                                 NSUInteger argumentIndex,
                                                 Class methodClass,
                                                 NSString *selectorString,
                                                 BOOL isClassMethod,
                                                 NSString * _Nullable scriptPath,
                                                 ASMethodNode *methodNode) {
    id value = [outObject isKindOfClass:[ASOutObject class]] ? ((ASOutObject *)outObject).value : nil;
    if ([value isKindOfClass:[ASNull class]]) {
        value = nil;
    }
    ASRaiseRuntimeError([NSString stringWithFormat:
                         @"Cannot convert out-parameter %lu of %c[%@ %@] from %@ to %@",
                         (unsigned long)(argumentIndex + 1),
                         isClassMethod ? '+' : '-',
                         NSStringFromClass(methodClass), selectorString,
                         value ? NSStringFromClass([value class]) : @"nil",
                         [ASBoxer displayNameForTypeEncoding:pointeeTypeEncoding.UTF8String]],
                        ASErrorCodeValueConversionFailed,
                        scriptPath ?: @"<unknown>",
                        methodNode.lineNumber);
}

static void ASForwardInvocationIMP(id self, SEL _cmd, NSInvocation *invocation) {
    // When self is a class object (class-method dispatch), object_getClass(self) is the
    // metaclass — but the method map is stored on the class object itself, so use self
    // directly as the lookup start.
    BOOL isClassDispatch = class_isMetaClass(object_getClass(self));
    Class cls = isClassDispatch ? (Class)self : object_getClass(self);
    NSString *selectorString = NSStringFromSelector(invocation.selector);

    // Walk the class hierarchy to find which class installed this method.
    Class methodClass = ASFindMethodMapClassForSelector(cls, selectorString);

    if (methodClass == Nil) {
        // Not an AppScript method — call super's forwardInvocation:.
        // Use the superclass of the class where our override is actually installed, not
        // class_getSuperclass(cls), to avoid re-entering our own IMP when cls is a subclass
        // of the class that has the override (e.g., a class cluster concrete class).
        Class overrideClass = ASFindLowestInstalledOverrideClass(cls);
        Class superClass = overrideClass ? class_getSuperclass(overrideClass) : class_getSuperclass(cls);
        struct objc_super superInfo = { .receiver = self, .super_class = superClass };
        ((void (*)(struct objc_super *, SEL, NSInvocation *))objc_msgSendSuper)(&superInfo,
                                                                                  @selector(forwardInvocation:),
                                                                                  invocation);
        return;
    }

    NSDictionary<NSString *, ASMethodNode *> *methodMap =
        objc_getAssociatedObject(methodClass, &ASMethodMapKey);
    NSString *scriptPath = objc_getAssociatedObject(methodClass, &ASScriptPathKey);
    ASInterpreter *interpreter = objc_getAssociatedObject(methodClass, &ASInterpreterKey);
    ASMethodNode *methodNode = methodMap[selectorString];
    // methodNode is guaranteed non-nil: ASFindMethodMapClassForSelector found it.

    // Box all arguments.
    NSUInteger paramCount = methodNode.parameterNames.count;
    NSMutableArray *arguments = [NSMutableArray arrayWithCapacity:paramCount];
    for (NSUInteger i = 0; i < paramCount; i++) {
        id boxed = [ASBoxer boxedArgumentAtIndex:i fromInvocation:invocation];
        [arguments addObject:boxed ?: [ASNull null]];
    }

    // Evaluate the method body via the interpreter.
    // Pass methodClass as the defining class so that [super ...] sends dispatch
    // starting from [methodClass superclass], matching objc_msgSendSuper semantics.
    id result = [interpreter evaluateMethodBody:methodNode.body
                                   withReceiver:self
                                  definingClass:methodClass
                                       selector:selectorString
                                      arguments:arguments
                                 parameterNames:methodNode.parameterNames
                                     scriptPath:scriptPath ?: @"<unknown>"];

    // Write back any object out-parameters (e.g. NSError **) that were boxed into ASOutObject.
    for (NSUInteger i = 0; i < paramCount; i++) {
        if (![ASBoxer writeBackObject:arguments[i] atArgumentIndex:i toInvocation:invocation]) {
            NSString *pointee = [ASBoxer pointeeTypeEncodingOfOutParameterAtIndex:i
                                                                      inSignature:invocation.methodSignature];
            ASRaiseOutParameterConversionFailure(arguments[i], pointee ?: @"?", i, methodClass,
                                                 selectorString, isClassDispatch, scriptPath, methodNode);
        }
    }

    // Unbox the result back into the invocation if the return type is non-void.
    const char *returnType = invocation.methodSignature.methodReturnType;
    if (returnType[0] != 'v' &&
        ![ASBoxer unboxObject:result intoReturnValueOfInvocation:invocation]) {
        ASRaiseReturnValueConversionFailure(result, returnType, methodClass, selectorString,
                                            isClassDispatch, scriptPath, methodNode);
    }

    // The invocation's return slot holds the object unretained, and ARC releases `result`
    // when this function returns, so the slot needs a reference of its own.
    //
    // A selector in the alloc, new, copy, mutableCopy or init family follows the naming convention
    // the compiler applies at every call site (asu-1y1, ADR 32): the caller expects an owned (+1)
    // result, and for init also expects the callee to consume the receiver it passed at +1.
    // Anything else is a conventional +0 return, so the result is autoreleased: an object created
    // by the script and owned by nothing else, such as an array literal, then outlives the call
    // until the caller can retain it (ADR 3).
    BOOL hasObjectResult = result != nil && ![result isKindOfClass:[ASNull class]] &&
                           ![result isKindOfClass:[NSNull class]];
    ASReturnOwnership ownership = (returnType[0] == '@')
        ? [ASBoxer returnOwnershipForSelector:invocation.selector] : ASReturnOwnershipNone;
    if (ownership != ASReturnOwnershipNone) {
        if (hasObjectResult) {
            // The caller's reference, which it releases when it is done. The static analyzer can't
            // see the hand-off through the invocation's return slot, hence the explicit call.
            objc_retain(result);
        }
        if (ownership == ASReturnOwnershipInitFamily && !isClassDispatch) {
            // Consume the receiver: hand the reference the caller passed to the autorelease pool,
            // so the receiver outlives the method body and an exception can't leak it.
            objc_autorelease(self);
        }
        return;
    }
    __autoreleasing id returnedObject = result;
    (void)returnedObject;
}

// ---------------------------------------------------------------------------
// methodSignatureForSelector: IMP — shared by all AppScript-installed classes.
// Prefers the real protocol/superclass signature so that primitive parameters
// (e.g., NSInteger row in NSTableViewDelegate) are boxed correctly by ASBoxer.
// Falls back to an all-id encoding when no real signature is available.
// ---------------------------------------------------------------------------

/// Walk cls and its superclass chain, checking all adopted protocols for a method
/// description matching `selector`. Returns the raw ObjC type encoding string
/// (from protocol data — valid for the lifetime of the process) or NULL if not found.
/// Checks both required and optional instance methods.
///
/// The full superclass walk is intentional: a class may implement a protocol method
/// whose declaration lives on a superclass (e.g. NSTableViewDataSource declared on an
/// ObjC superclass). Using the protocol encoding for the sentinel is always correct —
/// if a selector coincides with a protocol method (e.g. isEqual: from <NSObject>),
/// the protocol's primitive encoding (BOOL, NSUInteger, etc.) is what callers expect.
static const char *ASProtocolTypeEncodingForSelector(Class cls, SEL selector) {
    Class cursor = cls;
    while (cursor != Nil) {
        unsigned int protocolCount = 0;
        Protocol * __unsafe_unretained *protocols = class_copyProtocolList(cursor, &protocolCount);
        for (unsigned int i = 0; i < protocolCount; i++) {
            struct objc_method_description desc =
                protocol_getMethodDescription(protocols[i], selector, YES, YES);
            if (desc.name != NULL && desc.types != NULL) {
                free(protocols);
                return desc.types;
            }
            desc = protocol_getMethodDescription(protocols[i], selector, NO, YES);
            if (desc.name != NULL && desc.types != NULL) {
                free(protocols);
                return desc.types;
            }
        }
        if (protocols) free(protocols);
        cursor = class_getSuperclass(cursor);
    }

    // Fall back to any native superclass method implementation (ignoring our own
    // _objc_msgForward sentinels) so overrides of Cocoa superclass methods with
    // struct or primitive parameters/returns inherit the real runtime signature.
    cursor = cls;
    while (cursor != Nil) {
        Method m = class_getInstanceMethod(cursor, selector);
        if (m != NULL && method_getImplementation(m) != (IMP)_objc_msgForward) {
            return method_getTypeEncoding(m);
        }
        cursor = class_getSuperclass(cursor);
    }
    return NULL;
}

/// Search the protocols adopted by `cls` (and its superclasses) for a method description
/// matching `selector`. Returns nil if not found.
static NSMethodSignature *ASProtocolMethodSignatureForSelector(Class cls, SEL selector) {
    const char *types = ASProtocolTypeEncodingForSelector(cls, selector);
    return types ? [NSMethodSignature signatureWithObjCTypes:types] : nil;
}

static NSMethodSignature *ASMethodSignatureForSelectorIMP(id self, SEL _cmd, SEL selector) {
    BOOL isClassDispatch = class_isMetaClass(object_getClass(self));
    Class cls = isClassDispatch ? (Class)self : object_getClass(self);
    NSString *selectorString = NSStringFromSelector(selector);

    // Fast path: check per-class signature cache first.
    ASLockSigCache();
    NSMutableDictionary<NSString *, NSMethodSignature *> *sigCache =
        objc_getAssociatedObject(cls, &ASMethodSigCacheKey);
    NSMethodSignature *cachedSig = sigCache[selectorString];
    ASUnlockSigCache();
    if (cachedSig != nil) {
        return cachedSig;
    }

    // Walk the class hierarchy to find which class installed this method.
    Class methodClass = ASFindMethodMapClassForSelector(cls, selectorString);

    if (methodClass == Nil) {
        // Fall back to super's methodSignatureForSelector:.
        // Use the superclass of the class where our override is actually installed, not
        // class_getSuperclass(cls), to avoid re-entering our own IMP when cls is a subclass
        // of the class that has the override (e.g., a class cluster concrete class).
        Class overrideClass = ASFindLowestInstalledOverrideClass(cls);
        Class superClass = overrideClass ? class_getSuperclass(overrideClass) : class_getSuperclass(cls);
        struct objc_super superInfo = { .receiver = self, .super_class = superClass };
        return ((NSMethodSignature *(*)(struct objc_super *, SEL, SEL))objc_msgSendSuper)(&superInfo,
                                                                                            @selector(methodSignatureForSelector:),
                                                                                            selector);
    }

    // Prefer the real signature from a protocol the class conforms to (e.g.
    // NSTableViewDelegate declares tableView:viewForTableColumn:row: with an
    // NSInteger row parameter). Using the real signature ensures ASBoxer correctly
    // boxes/unboxes primitive parameters rather than misreading them as object pointers.
    NSMethodSignature *resolvedSig = ASProtocolMethodSignatureForSelector(cls, selector);
    if (resolvedSig == nil) {
        NSDictionary<NSString *, ASMethodNode *> *methodMap =
            objc_getAssociatedObject(methodClass, &ASMethodMapKey);
        ASMethodNode *methodNode = methodMap[selectorString];
        NSUInteger paramCount = methodNode.parameterNames.count;
        const char *encoding = ASTypeEncodingForParamCount(paramCount);
        resolvedSig = [NSMethodSignature signatureWithObjCTypes:encoding];
    }

    if (resolvedSig != nil) {
        ASLockSigCache();
        NSMutableDictionary<NSString *, NSMethodSignature *> *cache =
            objc_getAssociatedObject(cls, &ASMethodSigCacheKey);
        if (cache == nil) {
            cache = [NSMutableDictionary dictionary];
            objc_setAssociatedObject(cls, &ASMethodSigCacheKey, cache, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        cache[selectorString] = resolvedSig;
        ASUnlockSigCache();
    }
    return resolvedSig;
}

// ---------------------------------------------------------------------------
// Property getter/setter block helpers
// ---------------------------------------------------------------------------

// Returns the NSString * that serves as the associated-object key for a given property
// on a given class. The strings are stored in the global ASPropertyKeys dict under
// "ClassName.propertyName". The returned NSString * pointer is used as the key itself.
static NSString * ASPropertyKeyForClassAndName(NSString *className, NSString *propertyName) {
    NSString *compositeKey = [NSString stringWithFormat:@"%@.%@", className, propertyName];
    __block NSString *keyObject = nil;
    dispatch_sync(ASPropertyKeysQueue, ^{
        keyObject = ASPropertyKeys[compositeKey];
        if (keyObject == nil) {
            // Store the composite key string in the dict; its pointer identity is the assoc key.
            ASPropertyKeys[compositeKey] = compositeKey;
            keyObject = compositeKey;
        }
    });
    return keyObject;
}

// ---------------------------------------------------------------------------
// ASAddMatchingProtocolsToClass — auto-conforms an AppScript class to any
// ObjC protocol whose required instance methods are all present on the class.
//
// This runs after sentinels are installed so that class_getInstanceMethod
// finds the sentinel IMP for each AppScript-defined selector.
//
// Skips protocols with 0 required instance methods (pure marker protocols —
// matching them for every class is misleading).
// ---------------------------------------------------------------------------

typedef struct {
    Protocol * __unsafe_unretained protocol;
    SEL *requiredSelectors;
    unsigned int count;
} ASCachedProtocolInfo;

static ASCachedProtocolInfo *ASCachedProtocols = NULL;
static unsigned int ASCachedProtocolEntryCount = 0;
static unsigned int ASLastTotalProtocolCount = 0;

static void ASRefreshCachedProtocolsLocked(void) {
    unsigned int totalProtocolCount = 0;
    Protocol * __unsafe_unretained *allProtocols = objc_copyProtocolList(&totalProtocolCount);
    if (allProtocols == NULL) {
        return;
    }
    if (totalProtocolCount == ASLastTotalProtocolCount && ASCachedProtocols != NULL) {
        free(allProtocols);
        return;
    }

    if (ASCachedProtocols != NULL) {
        for (unsigned int i = 0; i < ASCachedProtocolEntryCount; i++) {
            free(ASCachedProtocols[i].requiredSelectors);
        }
        free(ASCachedProtocols);
        ASCachedProtocols = NULL;
        ASCachedProtocolEntryCount = 0;
    }

    ASCachedProtocols = (ASCachedProtocolInfo *)calloc(totalProtocolCount, sizeof(ASCachedProtocolInfo));
    unsigned int validCount = 0;
    for (unsigned int i = 0; i < totalProtocolCount; i++) {
        Protocol *proto = allProtocols[i];
        unsigned int methodCount = 0;
        struct objc_method_description *methods =
            protocol_copyMethodDescriptionList(proto, YES, YES, &methodCount);
        if (methodCount == 0) {
            if (methods) free(methods);
            continue;
        }
        SEL *sels = (SEL *)malloc(sizeof(SEL) * methodCount);
        for (unsigned int j = 0; j < methodCount; j++) {
            sels[j] = methods[j].name;
        }
        free(methods);
        ASCachedProtocols[validCount].protocol = proto;
        ASCachedProtocols[validCount].requiredSelectors = sels;
        ASCachedProtocols[validCount].count = methodCount;
        validCount++;
    }
    ASCachedProtocolEntryCount = validCount;
    ASLastTotalProtocolCount = totalProtocolCount;
    free(allProtocols);
}

// Simple open-addressed pointer hash set for SEL lookup (100% portable, lock-free).
typedef struct {
    SEL *slots;
    NSUInteger capacity;
    NSUInteger count;
} ASSelectorSet;

static void ASSelectorSetInit(ASSelectorSet *set, NSUInteger initialCapacity) {
    NSUInteger cap = 64;
    while (cap < initialCapacity) cap <<= 1;
    set->slots = (SEL *)calloc(cap, sizeof(SEL));
    set->capacity = cap;
    set->count = 0;
}

static void ASSelectorSetFree(ASSelectorSet *set) {
    free(set->slots);
    set->slots = NULL;
    set->capacity = 0;
    set->count = 0;
}

static inline NSUInteger ASSelectorHash(SEL sel, NSUInteger mask) {
    uintptr_t h = (uintptr_t)sel_getName(sel);
    h ^= (h >> 16);
    h *= (uintptr_t)0x45d9f3bUL;
    h ^= (h >> 16);
    return (NSUInteger)(h & mask);
}

static void ASSelectorSetInsert(ASSelectorSet *set, SEL sel) {
    if (sel == NULL) return;
    if ((set->count + 1) * 2 > set->capacity) {
        NSUInteger newCap = set->capacity << 1;
        SEL *newSlots = (SEL *)calloc(newCap, sizeof(SEL));
        NSUInteger newMask = newCap - 1;
        for (NSUInteger i = 0; i < set->capacity; i++) {
            SEL existing = set->slots[i];
            if (existing != NULL) {
                NSUInteger idx = ASSelectorHash(existing, newMask);
                while (newSlots[idx] != NULL) {
                    idx = (idx + 1) & newMask;
                }
                newSlots[idx] = existing;
            }
        }
        free(set->slots);
        set->slots = newSlots;
        set->capacity = newCap;
    }
    NSUInteger mask = set->capacity - 1;
    NSUInteger idx = ASSelectorHash(sel, mask);
    while (set->slots[idx] != NULL) {
        if (set->slots[idx] == sel) {
            return;
        }
        idx = (idx + 1) & mask;
    }
    set->slots[idx] = sel;
    set->count++;
}

static inline BOOL ASSelectorSetContains(const ASSelectorSet *set, SEL sel) {
    if (sel == NULL || set->capacity == 0) return NO;
    NSUInteger mask = set->capacity - 1;
    NSUInteger idx = ASSelectorHash(sel, mask);
    while (set->slots[idx] != NULL) {
        if (set->slots[idx] == sel) {
            return YES;
        }
        idx = (idx + 1) & mask;
    }
    return NO;
}

static void ASAddMatchingProtocolsToClass(Class cls) {
    // Collect all instance selectors on cls and its superclass chain once into a pointer set.
    ASSelectorSet selSet;
    ASSelectorSetInit(&selSet, 256);
    for (Class cursor = cls; cursor != Nil; cursor = class_getSuperclass(cursor)) {
        unsigned int mCount = 0;
        Method *methods = class_copyMethodList(cursor, &mCount);
        for (unsigned int i = 0; i < mCount; i++) {
            ASSelectorSetInsert(&selSet, method_getName(methods[i]));
        }
        if (methods) free(methods);
    }

    ASLockProtocolCache();
    ASRefreshCachedProtocolsLocked();

    for (unsigned int i = 0; i < ASCachedProtocolEntryCount; i++) {
        ASCachedProtocolInfo *info = &ASCachedProtocols[i];
        BOOL allPresent = YES;
        for (unsigned int j = 0; j < info->count; j++) {
            if (!ASSelectorSetContains(&selSet, info->requiredSelectors[j])) {
                allPresent = NO;
                break;
            }
        }
        if (allPresent && !class_conformsToProtocol(cls, info->protocol)) {
            class_addProtocol(cls, info->protocol);
        }
    }

    ASUnlockProtocolCache();
    ASSelectorSetFree(&selSet);
}

// ---------------------------------------------------------------------------
// Private implementation
// ---------------------------------------------------------------------------

@interface ASRuntimeInstaller ()
@property (nonatomic, strong) ASInterpreter *interpreter;
@end

@implementation ASRuntimeInstaller

// ---------------------------------------------------------------------------
// Class setup
// ---------------------------------------------------------------------------

+ (void)initialize {
    if (self == [ASRuntimeInstaller class]) {
        ASPropertyKeysQueue = dispatch_queue_create("_ASPropertyKeysQueue", DISPATCH_QUEUE_SERIAL);
        ASPropertyKeys = [NSMutableDictionary dictionary];
        ASRegisteredClassesQueue = dispatch_queue_create("_ASRegisteredClassesQueue", DISPATCH_QUEUE_SERIAL);
        ASRegisteredClassValues = [NSMutableArray array];
    }
}

+ (nullable ASMethodNode *)appScriptMethodNodeForSuperDispatch:(Class)startClass
                                                      selector:(NSString *)selectorString
                                                 definingClass:(Class _Nullable * _Nullable)outDefiningClass {
    return [self appScriptMethodNodeForDirectDispatch:startClass
                                             selector:selectorString
                                        definingClass:outDefiningClass
                                           scriptPath:NULL];
}

+ (nullable ASMethodNode *)appScriptMethodNodeForDirectDispatch:(Class)startClass
                                                       selector:(NSString *)selectorString
                                                  definingClass:(Class _Nullable * _Nullable)outDefiningClass
                                                     scriptPath:(NSString * _Nullable * _Nullable)outScriptPath {
    Class methodClass = ASFindMethodMapClassForSelector(startClass, selectorString);
    if (methodClass == Nil) {
        return nil;
    }
    NSDictionary<NSString *, ASMethodNode *> *map = objc_getAssociatedObject(methodClass, &ASMethodMapKey);
    ASMethodNode *methodNode = map[selectorString];
    if (outDefiningClass != NULL) {
        *outDefiningClass = methodClass;
    }
    if (outScriptPath != NULL) {
        *outScriptPath = objc_getAssociatedObject(methodClass, &ASScriptPathKey);
    }
    return methodNode;
}

+ (nullable id)checkedReturnValue:(nullable id)value
                       ofSelector:(NSString *)selectorString
                    definingClass:(Class)definingClass
                    isClassMethod:(BOOL)isClassMethod {
    Method m = isClassMethod ? class_getClassMethod(definingClass, NSSelectorFromString(selectorString))
                             : class_getInstanceMethod(definingClass, NSSelectorFromString(selectorString));
    const char *typeEncoding = m ? method_getTypeEncoding(m) : NULL;
    if (typeEncoding == NULL) {
        return value;
    }
    NSMethodSignature *sig = [NSMethodSignature signatureWithObjCTypes:typeEncoding];
    const char *returnType = sig.methodReturnType;
    if (returnType[0] == 'v') {
        return nil;
    }
    if (returnType[0] == '@') {
        return value;
    }

    // Round-trip through the declared C type, exactly as forwarding through the
    // ObjC runtime would (unbox into the return slot, then box what the caller sees).
    NSUInteger size = sig.methodReturnLength;
    void *buffer = alloca(size);
    memset(buffer, 0, size);
    if (![ASBoxer unboxObject:value intoBytes:buffer ofSize:size typeEncoding:returnType]) {
        NSDictionary<NSString *, ASMethodNode *> *map = objc_getAssociatedObject(definingClass, &ASMethodMapKey);
        ASRaiseReturnValueConversionFailure(value, returnType, definingClass, selectorString, isClassMethod,
                                            objc_getAssociatedObject(definingClass, &ASScriptPathKey),
                                            map[selectorString]);
    }
    return [ASBoxer boxedObjectFromBytes:buffer typeEncoding:returnType];
}

+ (NSArray<Class> *)registeredClasses {
    __block NSArray<NSValue *> *snapshot;
    dispatch_sync(ASRegisteredClassesQueue, ^{
        snapshot = [ASRegisteredClassValues copy];
    });
    NSMutableArray<Class> *result = [NSMutableArray arrayWithCapacity:snapshot.count];
    for (NSValue *v in snapshot) {
        [result addObject:v.nonretainedObjectValue];
    }
    return [result copy];
}

+ (BOOL)isScriptDefinedClass:(Class)cls {
    if (cls == Nil) {
        return NO;
    }
    NSValue *value = [NSValue valueWithNonretainedObject:cls];
    __block BOOL found = NO;
    dispatch_sync(ASRegisteredClassesQueue, ^{
        found = [ASRegisteredClassValues containsObject:value];
    });
    return found;
}

+ (BOOL)scriptImplementsSelector:(NSString *)selector onClass:(Class)cls isClassMethod:(BOOL)isClassMethod {
    if (cls == Nil || selector.length == 0) {
        return NO;
    }
    // Associated objects aren't inherited, so this is cls's own map. The installer keeps
    // class and instance methods in the same map, so the node says which this one is.
    NSDictionary<NSString *, ASMethodNode *> *map = objc_getAssociatedObject(cls, &ASMethodMapKey);
    ASMethodNode *node = map[selector];
    return node != nil && node.isClassMethod == isClassMethod;
}

// ---------------------------------------------------------------------------
// Init
// ---------------------------------------------------------------------------

- (instancetype)init {
    self = [super init];
    if (self) {
        _interpreter = [[ASInterpreter alloc] init];
    }
    return self;
}

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

- (BOOL)installNodes:(NSArray<ASASTNode *> *)nodes
          scriptPath:(NSString *)scriptPath
               error:(NSError **)error {
    for (ASASTNode *node in nodes) {
        if ([node isKindOfClass:[ASClassDefinitionNode class]]) {
            ASClassDefinitionNode *classDef = (ASClassDefinitionNode *)node;
            if (![self installClassDefinition:classDef scriptPath:scriptPath error:error]) {
                return NO;
            }
        } else if ([node isKindOfClass:[ASCategoryDefinitionNode class]]) {
            ASCategoryDefinitionNode *categoryDef = (ASCategoryDefinitionNode *)node;
            if (![self installCategoryDefinition:categoryDef scriptPath:scriptPath error:error]) {
                return NO;
            }
        }
        // Other node types are silently ignored.
    }
    return YES;
}

// ---------------------------------------------------------------------------
// Class definition installation
// ---------------------------------------------------------------------------

- (BOOL)installClassDefinition:(ASClassDefinitionNode *)classDef
                    scriptPath:(NSString *)scriptPath
                         error:(NSError **)error {
    NSString *className = classDef.className;
    NSString *superclassName = classDef.superclassName ?: @"NSObject";

    // 1. Look up the superclass.
    Class superclass = NSClassFromString(superclassName);
    if (superclass == Nil) {
        if (error) {
            *error = [NSError errorWithDomain:ASRuntimeInstallerErrorDomain
                                         code:ASRuntimeInstallerErrorUnknownSuperclass
                                     userInfo:@{
                NSLocalizedDescriptionKey: [NSString stringWithFormat:
                    @"Unknown superclass '%@' for class '%@' in %@",
                    superclassName, className, scriptPath],
            }];
        }
        return NO;
    }

    // 2. Check for duplicate class.
    if (NSClassFromString(className) != Nil) {
        if (error) {
            *error = [NSError errorWithDomain:ASRuntimeInstallerErrorDomain
                                         code:ASRuntimeInstallerErrorDuplicateClass
                                     userInfo:@{
                NSLocalizedDescriptionKey: [NSString stringWithFormat:
                    @"Class '%@' is already registered in %@",
                    className, scriptPath],
            }];
        }
        return NO;
    }

    // 2b. Resolve every protocol in the conformance list before allocating anything, so an
    //     unregistered protocol fails the install without leaving a class pair behind.
    //     Protocol objects live for the whole process, so they are kept
    //     as unretained pointers.
    NSMutableArray<NSValue *> *protocols = [NSMutableArray array];
    NSMutableArray<NSString *> *missingProtocols = [NSMutableArray array];
    for (NSString *protocolName in classDef.protocolNames) {
        Protocol *proto = objc_getProtocol(protocolName.UTF8String);
        if (proto != NULL) {
            [protocols addObject:[NSValue valueWithPointer:(__bridge const void *)proto]];
        } else {
            [missingProtocols addObject:protocolName];
        }
    }
    if (missingProtocols.count > 0) {
        if (error) {
            BOOL plural = missingProtocols.count > 1;
            NSString *quoted = [NSString stringWithFormat:@"'%@'",
                                [missingProtocols componentsJoinedByString:@"', '"]];
            NSString *reference = plural
                ? @"@protocol(...)"
                : [NSString stringWithFormat:@"@protocol(%@)", missingProtocols.firstObject];
            *error = [NSError errorWithDomain:ASRuntimeInstallerErrorDomain
                                         code:ASRuntimeInstallerErrorUnknownProtocol
                                     userInfo:@{
                NSLocalizedDescriptionKey: [NSString stringWithFormat:
                    @"Unknown protocol%@ %@ in conformance list of class '%@' at %@:%lu. "
                    @"%@ registered: reference %@ with %@ in compiled code, or load the "
                    @"library that defines %@ before loading this script.",
                    plural ? @"s" : @"", quoted, className, scriptPath,
                    (unsigned long)classDef.lineNumber,
                    plural ? @"They aren't" : @"It isn't",
                    plural ? @"each" : @"it",
                    reference,
                    plural ? @"them" : @"it"],
            }];
        }
        return NO;
    }

    // 3. Allocate the class pair.
    Class newClass = objc_allocateClassPair(superclass, className.UTF8String, 0);
    if (newClass == Nil) {
        // objc_allocateClassPair can return nil if the name is taken (race condition).
        if (error) {
            *error = [NSError errorWithDomain:ASRuntimeInstallerErrorDomain
                                         code:ASRuntimeInstallerErrorDuplicateClass
                                     userInfo:@{
                NSLocalizedDescriptionKey: [NSString stringWithFormat:
                    @"Failed to allocate class pair for '%@' in %@",
                    className, scriptPath],
            }];
        }
        return NO;
    }

    // 4. Add the protocol conformances resolved in step 2b.
    for (NSValue *protocolValue in protocols) {
        class_addProtocol(newClass, (__bridge Protocol *)protocolValue.pointerValue);
    }

    // 5. Install forwardInvocation: and methodSignatureForSelector: overrides on both
    //    the class (for instance methods) and its metaclass (for class methods).
    [self installForwardingOverridesOnClass:newClass];
    [self installForwardingOverridesOnClass:object_getClass(newClass)];

    // 6. Build the per-class method map (selector string → ASMethodNode).
    NSMutableDictionary<NSString *, ASMethodNode *> *methodMap = [NSMutableDictionary dictionary];
    for (ASMethodNode *methodNode in classDef.methods) {
        methodMap[methodNode.selector] = methodNode;
    }

    // Store the method map and supporting data as associated objects on the *class object*.
    objc_setAssociatedObject(newClass, &ASMethodMapKey,
                             [methodMap copy],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(newClass, &ASScriptPathKey,
                             scriptPath,
                             OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject(newClass, &ASInterpreterKey,
                             self.interpreter,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    // 7. Add properties and synthesize KVC accessors.
    for (ASPropertyNode *propertyNode in classDef.properties) {
        [self addProperty:propertyNode toClass:newClass className:className];
    }

    // 8. Register the class pair before installing sentinels so that
    //    class_copyProtocolList returns the protocols added in step 4.
    objc_registerClassPair(newClass);

    // 9. Install sentinel IMP for each method selector (routes through forwarding).
    //    Done after registration so ASProtocolTypeEncodingForSelector can walk the
    //    protocol list and return the correct encoding (e.g., BOOL instead of id).
    for (ASMethodNode *methodNode in classDef.methods) {
        [self installSentinelForMethodNode:methodNode onClass:newClass];
    }

    // 10. Auto-conform to any ObjC protocol whose required instance methods are all
    //     present on this class (sentinels installed in step 9 satisfy the check).
    ASAddMatchingProtocolsToClass(newClass);

    // 10b. Refresh sentinel type encodings in case auto-conformed protocols declare
    //      more specific signatures (e.g. BOOL returns, struct args, or NSError ** out-params).
    for (ASMethodNode *methodNode in classDef.methods) {
        SEL sel = NSSelectorFromString(methodNode.selector);
        Class targetClass = methodNode.isClassMethod ? object_getClass(newClass) : newClass;
        const char *encoding = ASProtocolTypeEncodingForSelector(targetClass, sel);
        if (encoding != NULL) {
            class_replaceMethod(targetClass, sel, (IMP)_objc_msgForward, encoding);
        }
    }

    // 11. Record in the global AppScript class registry.
    NSValue *classValue = [NSValue valueWithNonretainedObject:newClass];
    dispatch_sync(ASRegisteredClassesQueue, ^{
        [ASRegisteredClassValues addObject:classValue];
    });

    return YES;
}

// ---------------------------------------------------------------------------
// Category definition installation
// ---------------------------------------------------------------------------

- (BOOL)installCategoryDefinition:(ASCategoryDefinitionNode *)categoryDef
                        scriptPath:(NSString *)scriptPath
                             error:(NSError **)error {
    NSString *className = categoryDef.className;

    // 1. Look up the existing class.
    Class existingClass = NSClassFromString(className);
    if (existingClass == Nil) {
        if (error) {
            *error = [NSError errorWithDomain:ASRuntimeInstallerErrorDomain
                                         code:ASRuntimeInstallerErrorUnknownClass
                                     userInfo:@{
                NSLocalizedDescriptionKey: [NSString stringWithFormat:
                    @"Unknown class '%@' for category '%@' in %@",
                    className, categoryDef.categoryName, scriptPath],
            }];
        }
        return NO;
    }

    // Retrieve or create the per-class method map.
    NSMutableDictionary<NSString *, ASMethodNode *> *methodMap =
        [(NSDictionary *)objc_getAssociatedObject(existingClass, &ASMethodMapKey) mutableCopy];
    if (methodMap == nil) {
        methodMap = [NSMutableDictionary dictionary];
    }

    // Install forwardInvocation:/methodSignatureForSelector: if not already present
    // (the class may be a plain NSObject subclass, not previously installed by us).
    [self installForwardingOverridesOnClass:existingClass];

    // Ensure interpreter and script path are set.
    if (objc_getAssociatedObject(existingClass, &ASInterpreterKey) == nil) {
        objc_setAssociatedObject(existingClass, &ASInterpreterKey,
                                 self.interpreter,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (objc_getAssociatedObject(existingClass, &ASScriptPathKey) == nil) {
        objc_setAssociatedObject(existingClass, &ASScriptPathKey,
                                 scriptPath,
                                 OBJC_ASSOCIATION_COPY_NONATOMIC);
    }

    // 2. For each method node, install a sentinel IMP using class_replaceMethod (category semantics).
    for (ASMethodNode *methodNode in categoryDef.methods) {
        methodMap[methodNode.selector] = methodNode;
        SEL sel = NSSelectorFromString(methodNode.selector);
        const char *encoding = ASProtocolTypeEncodingForSelector(existingClass, sel);
        if (encoding == NULL) {
            encoding = ASTypeEncodingForParamCount(methodNode.parameterNames.count);
        }
        // Categories replace existing implementations.
        class_replaceMethod(existingClass, sel, (IMP)_objc_msgForward, encoding);
    }

    // Update the method map associated object and invalidate cached method signatures.
    objc_setAssociatedObject(existingClass, &ASMethodMapKey,
                             [methodMap copy],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    ASLockSigCache();
    NSMutableDictionary *sigCache = objc_getAssociatedObject(existingClass, &ASMethodSigCacheKey);
    [sigCache removeAllObjects];
    ASUnlockSigCache();

    // Auto-conform to matching protocols, but only for AppScript-registered classes.
    // Avoid mutating conformance on arbitrary Cocoa classes.
    NSValue *existingClassValue = [NSValue valueWithNonretainedObject:existingClass];
    __block BOOL isRegistered = NO;
    dispatch_sync(ASRegisteredClassesQueue, ^{
        isRegistered = [ASRegisteredClassValues containsObject:existingClassValue];
    });
    if (isRegistered) {
        ASAddMatchingProtocolsToClass(existingClass);
    }

    return YES;
}

// ---------------------------------------------------------------------------
// Install forwardInvocation: and methodSignatureForSelector: on a class
// (idempotent — checks for existing override before installing).
// ---------------------------------------------------------------------------

- (void)installForwardingOverridesOnClass:(Class)cls {
    // imp_implementationWithBlock: the block's first arg is `self`; subsequent args are the
    // method's explicit parameters (self and _cmd are NOT in the block signature).

    // methodSignatureForSelector: — type encoding "@@::" (returns id, takes id self + SEL _cmd + SEL sel)
    SEL msfsSel = @selector(methodSignatureForSelector:);
    IMP msfsIMP = imp_implementationWithBlock(^NSMethodSignature *(id blockSelf, SEL selector) {
        return ASMethodSignatureForSelectorIMP(blockSelf, NULL, selector);
    });
    class_replaceMethod(cls, msfsSel, msfsIMP, "@@::");

    // forwardInvocation: — type encoding "v@:@" (returns void, takes id self + SEL _cmd + id inv)
    SEL fiSel = @selector(forwardInvocation:);
    IMP fiIMP = imp_implementationWithBlock(^void(id blockSelf, NSInvocation *inv) {
        ASForwardInvocationIMP(blockSelf, NULL, inv);
    });
    class_replaceMethod(cls, fiSel, fiIMP, "v@:@");
}

// ---------------------------------------------------------------------------
// Install sentinel IMP (routes through _objc_msgForward) for a method node.
// ---------------------------------------------------------------------------

- (void)installSentinelForMethodNode:(ASMethodNode *)methodNode onClass:(Class)cls {
    SEL sel = NSSelectorFromString(methodNode.selector);
    // Class methods must be installed on the metaclass so the ObjC runtime finds them
    // when the selector is sent to the class object itself.
    Class targetClass = methodNode.isClassMethod ? object_getClass(cls) : cls;
    // Use the protocol encoding if one exists; falls back to all-id for AppScript-only methods.
    // See ASProtocolTypeEncodingForSelector for the rationale behind the full superclass walk.
    const char *encoding = ASProtocolTypeEncodingForSelector(targetClass, sel);
    if (encoding == NULL) {
        encoding = ASTypeEncodingForParamCount(methodNode.parameterNames.count);
    }
    class_addMethod(targetClass, sel, (IMP)_objc_msgForward, encoding);
}

// ---------------------------------------------------------------------------
// Property synthesis
// ---------------------------------------------------------------------------

- (void)addProperty:(ASPropertyNode *)propertyNode
            toClass:(Class)cls
          className:(NSString *)className {
    NSString *propertyName = propertyNode.propertyName;
    NSArray<NSString *> *modifiers = propertyNode.modifiers;

    // Check dynamic modifier — skip synthesis entirely.
    if ([modifiers containsObject:@"dynamic"]) {
        return;
    }

    BOOL isReadonly = [modifiers containsObject:@"readonly"];
    BOOL isCopy = [modifiers containsObject:@"copy"];
    BOOL isWeak = [modifiers containsObject:@"weak"];
    // Weak properties use ASWeakPropertyBox retained by OBJC_ASSOCIATION_RETAIN_NONATOMIC.
    // The box's __weak ivar is zeroed by ARC when the referent is deallocated.
    objc_AssociationPolicy policy = isCopy
        ? OBJC_ASSOCIATION_COPY_NONATOMIC
        : OBJC_ASSOCIATION_RETAIN_NONATOMIC;

    // Register the property with ObjC runtime metadata.
    // Each objc_property_attribute_t has a single-character `name` (the attribute code)
    // and a `value` (the type encoding or empty string for flag attributes).
    //   T@ → object type
    //   & → strong retain
    //   C → copy
    //   W → weak
    //   R → readonly
    // We build a small attribute list on the stack.
    objc_property_attribute_t propAttrs[4];
    unsigned int attrCount = 0;
    propAttrs[attrCount++] = (objc_property_attribute_t){ .name = "T", .value = "@" };
    if (isCopy) {
        propAttrs[attrCount++] = (objc_property_attribute_t){ .name = "C", .value = "" };
        propAttrs[attrCount++] = (objc_property_attribute_t){ .name = "&", .value = "" };
    } else if (isWeak) {
        propAttrs[attrCount++] = (objc_property_attribute_t){ .name = "W", .value = "" };
    } else {
        // strong (default)
        propAttrs[attrCount++] = (objc_property_attribute_t){ .name = "&", .value = "" };
    }
    if (isReadonly) {
        propAttrs[attrCount++] = (objc_property_attribute_t){ .name = "R", .value = "" };
    }
    class_addProperty(cls, propertyName.UTF8String, propAttrs, attrCount);

    // Retrieve/create the key string for this property's associated object.
    NSString *keyObject = ASPropertyKeyForClassAndName(className, propertyName);

    // The method map was stored as an associated object in the step before property synthesis.
    // Skip synthesizing any accessor whose selector is already covered by an AppScript method
    // definition — the custom method takes priority, matching Objective-C @synthesize semantics.
    NSDictionary<NSString *, ASMethodNode *> *methodMap =
        objc_getAssociatedObject(cls, &ASMethodMapKey);

    // --- Getter ---
    SEL getterSel = NSSelectorFromString(propertyName);
    if (methodMap[propertyName] == nil) {
        IMP getterIMP;
        if (isWeak) {
            getterIMP = imp_implementationWithBlock(^id(id blockSelf) {
                ASWeakPropertyBox *box = objc_getAssociatedObject(blockSelf,
                                             (__bridge const void *)keyObject);
                return box.value;  // nil if never set or referent was deallocated
            });
        } else {
            getterIMP = imp_implementationWithBlock(^id(id blockSelf) {
                return objc_getAssociatedObject(blockSelf, (__bridge const void *)keyObject);
            });
        }
        class_addMethod(cls, getterSel, getterIMP, "@@:");
    }

    if (isReadonly) {
        return;
    }

    // --- Setter ---
    // Build setFoo: selector from property name.
    NSString *setterName = [NSString stringWithFormat:@"set%@%@:",
                            [[propertyName substringToIndex:1] uppercaseString],
                            [propertyName substringFromIndex:1]];
    if (methodMap[setterName] == nil) {
        SEL setterSel = NSSelectorFromString(setterName);

        IMP setterIMP;
        if (isWeak) {
            setterIMP = imp_implementationWithBlock(^void(id blockSelf, id value) {
                ASWeakPropertyBox *box = [ASWeakPropertyBox new];
                box.value = value;
                objc_setAssociatedObject(blockSelf,
                                         (__bridge const void *)keyObject,
                                         box,
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            });
        } else {
            // Capture policy and keyObject in a block; capture by value.
            objc_AssociationPolicy capturedPolicy = policy;
            setterIMP = imp_implementationWithBlock(^void(id blockSelf, id value) {
                objc_setAssociatedObject(blockSelf, (__bridge const void *)keyObject, value, capturedPolicy);
            });
        }
        class_addMethod(cls, setterSel, setterIMP, "v@:@");
    }
}

@end
