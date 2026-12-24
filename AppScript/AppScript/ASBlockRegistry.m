// SPDX-License-Identifier: AGPL-3.0-or-later
//
// ASBlockRegistry.m — Registry of the block signatures Cocoa methods expect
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

#import <AppScript/ASBlockRegistry.h>
#import <objc/runtime.h>
#ifdef __APPLE__
#import <os/lock.h>
#else
#import <pthread.h>
#endif

static NSString *ASBlockRegistryKey(NSString *className, BOOL isClassMethod, NSString *selectorName,
                                    NSUInteger argumentIndex) {
    return [NSString stringWithFormat:@"%@|%c|%@|%lu", className, isClassMethod ? '+' : '-',
            selectorName, (unsigned long)argumentIndex];
}

typedef struct {
    Class cls;
    SEL sel;
    NSUInteger argIndex;
    BOOL isClassMethod;
    BOOL occupied;
    __unsafe_unretained ASBridgeSupportBlockSignature *signature;
} ASBlockCacheEntry;

#define AS_BLOCK_CACHE_SIZE 512
#define AS_BLOCK_CACHE_MASK (AS_BLOCK_CACHE_SIZE - 1)

static inline NSUInteger ASBlockCacheHash(Class cls, SEL sel, NSUInteger argIndex, BOOL isClassMethod) {
    uintptr_t h = (uintptr_t)cls;
    h ^= ((uintptr_t)sel_getName(sel) * (uintptr_t)2654435761UL);
    h ^= (h >> 16);
    h ^= (argIndex * 31) ^ (isClassMethod ? 1 : 0);
    return (NSUInteger)(h & AS_BLOCK_CACHE_MASK);
}

@implementation ASBlockRegistry {
#ifdef __APPLE__
    os_unfair_lock _lock;
#else
    pthread_mutex_t _lock;
#endif
    NSMutableDictionary<NSString *, ASBridgeSupportBlockSignature *> *_table;
    ASBlockCacheEntry _cache[AS_BLOCK_CACHE_SIZE];
}

static inline void ASBlockRegistryLock(ASBlockRegistry *self) {
#ifdef __APPLE__
    os_unfair_lock_lock(&self->_lock);
#else
    pthread_mutex_lock(&self->_lock);
#endif
}

static inline void ASBlockRegistryUnlock(ASBlockRegistry *self) {
#ifdef __APPLE__
    os_unfair_lock_unlock(&self->_lock);
#else
    pthread_mutex_unlock(&self->_lock);
#endif
}

+ (ASBlockRegistry *)sharedRegistry {
    static ASBlockRegistry *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        shared = [[ASBlockRegistry alloc] init];
    });
    return shared;
}

- (instancetype)init {
    self = [super init];
    if (self) {
#ifdef __APPLE__
        _lock = OS_UNFAIR_LOCK_INIT;
#else
        pthread_mutex_init(&_lock, NULL);
#endif
        _table = [NSMutableDictionary dictionary];
        memset(_cache, 0, sizeof(_cache));
        [self registerBuiltInSignatures];
    }
    return self;
}

#ifndef __APPLE__
- (void)dealloc {
    pthread_mutex_destroy(&_lock);
}
#endif

/// Signatures for the framework's own block-taking helpers, so they work where BridgeSupport isn't
/// available (GNUstep) and without loading any.
- (void)registerBuiltInSignatures {
    NSArray<NSString *> *none = @[];
    void (^add)(NSString *, NSString *, NSUInteger, NSArray<NSString *> *, NSString *) =
        ^(NSString *className, NSString *selectorName, NSUInteger index, NSArray<NSString *> *params, NSString *ret) {
            [self registerSignature:[[ASBridgeSupportBlockSignature alloc] initWithClassName:className
                                                                                selectorName:selectorName
                                                                               isClassMethod:NO
                                                                               argumentIndex:index
                                                                      parameterTypeEncodings:params
                                                                          returnTypeEncoding:ret]];
        };
    add(@"NSNumber", @"ifTrue:ifFalse:", 0, none, @"@");
    add(@"NSNumber", @"ifTrue:ifFalse:", 1, none, @"@");
    add(@"NSNumber", @"ifTrue:", 0, none, @"@");
    add(@"NSNumber", @"ifFalse:", 0, none, @"@");
    add(@"NSObject", @"do:while:", 0, none, @"@");
    add(@"NSObject", @"do:while:", 1, none, @"@");
    add(@"NSObject", @"do:until:", 0, none, @"@");
    add(@"NSObject", @"do:until:", 1, none, @"@");
    // The native NSArray methods that took the place of the removed as_sortedArrayUsingBlock: helper
    // (asu-i7f), so sorting and enumerating with a block work on GNUstep too.
    add(@"NSArray", @"sortedArrayUsingComparator:", 0, (@[@"@", @"@"]), @"q");
    add(@"NSArray", @"enumerateObjectsUsingBlock:", 0, (@[@"@", @"Q", @"^B"]), @"v");
}

- (void)registerSignature:(ASBridgeSupportBlockSignature *)signature {
    NSString *key = ASBlockRegistryKey(signature.className, signature.isClassMethod,
                                       signature.selectorName, signature.argumentIndex);
    ASBlockRegistryLock(self);
    self->_table[key] = signature;
    memset(self->_cache, 0, sizeof(self->_cache));
    ASBlockRegistryUnlock(self);
}

- (void)registerSignatures:(NSArray<ASBridgeSupportBlockSignature *> *)signatures {
    ASBlockRegistryLock(self);
    for (ASBridgeSupportBlockSignature *signature in signatures) {
        NSString *key = ASBlockRegistryKey(signature.className, signature.isClassMethod,
                                           signature.selectorName, signature.argumentIndex);
        self->_table[key] = signature;
    }
    memset(self->_cache, 0, sizeof(self->_cache));
    ASBlockRegistryUnlock(self);
}

- (nullable ASBridgeSupportBlockSignature *)signatureForReceiver:(id)receiver
                                                         selector:(SEL)selector
                                                    argumentIndex:(NSUInteger)argumentIndex {
    if (receiver == nil) {
        return nil;
    }
    BOOL isClassMethod = class_isMetaClass(object_getClass(receiver));
    Class start = isClassMethod ? (Class)receiver : object_getClass(receiver);
    NSUInteger bucket = ASBlockCacheHash(start, selector, argumentIndex, isClassMethod);

    ASBlockRegistryLock(self);
    ASBlockCacheEntry *entry = &self->_cache[bucket];
    if (entry->occupied &&
        entry->cls == start &&
        entry->sel == selector &&
        entry->argIndex == argumentIndex &&
        entry->isClassMethod == isClassMethod) {
        ASBridgeSupportBlockSignature *cached = entry->signature;
        ASBlockRegistryUnlock(self);
        return cached;
    }

    NSString *selectorName = NSStringFromSelector(selector);
    ASBridgeSupportBlockSignature *found = nil;
    for (Class cls = start; cls != Nil && found == nil; cls = class_getSuperclass(cls)) {
        found = self->_table[ASBlockRegistryKey(NSStringFromClass(cls), isClassMethod,
                                                selectorName, argumentIndex)];
    }

    // `_table` retains `found` until `registerSignature:` replaces it and clears `_cache`.
    entry->cls = start;
    entry->sel = selector;
    entry->argIndex = argumentIndex;
    entry->isClassMethod = isClassMethod;
    entry->signature = found;
    entry->occupied = YES;
    ASBlockRegistryUnlock(self);
    return found;
}

@end
