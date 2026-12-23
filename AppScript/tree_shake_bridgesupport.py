#!/usr/bin/env python3
"""
tree_shake_bridgesupport.py — Filter BridgeSupport files to only include
symbols referenced by .appscript source files.

Usage:
    tree_shake_bridgesupport.py --output-dir <path> \
        --search-path <dir> [--search-path <dir> ...] \
        --scripts <file1.appscript> [file2.appscript ...]

Search paths are directories containing .bridgesupport files, either
directly or in framework bundle subdirectories. Common values:
    /System/Library/BridgeSupport
    /System/Library/Frameworks
    $(SDKROOT)/System/Library/Frameworks

For each framework referenced via AS<FrameworkName> in the scripts (where
a corresponding .bridgesupport file is found), the script parses the XML,
filters it to keep only referenced functions, constants, and enums, and
writes the result to the output directory.

Structs and class/method entries are kept in full for referenced
frameworks because they are small and often referenced indirectly
(via method signatures, block type encodings, etc.).
"""

import argparse
import os
import re
import sys
import xml.etree.ElementTree as ET

# AppScript runtime classes that start with "AS" but are NOT BridgeSupport
# proxy classes. First-pass filter before checking filesystem.
APPSCRIPT_RUNTIME_CLASSES = {
    'ASLoader', 'ASInterpreter', 'ASParser', 'ASLexer', 'ASASTNode',
    'ASBoxer', 'ASNull', 'ASOutObject', 'ASStructValue', 'ASScope',
    'ASRuntimeInstaller', 'ASBlockRegistry', 'ASBlockTrampoline',
    'ASBridgeSupportParser', 'ASBridgeSupportDocument', 'ASBridgeSupportInstaller',
    'ASBridgeSupportFunction', 'ASBridgeSupportConstant', 'ASBridgeSupportEnumeration',
    'ASBridgeSupportStruct', 'ASBridgeSupportStructField', 'ASBridgeSupportBlockSignature',
    'ASExceptionContext', 'ASLoggingExceptionHandler', 'ASUncaughtExceptionHandler',
    'ASFfiSupport', 'ASToken', 'ASMethodNode', 'ASPropertyNode', 'ASClassDefinitionNode',
    'ASCategoryDefinitionNode', 'ASMessageSendNode', 'ASAssignmentNode',
    'ASVariableDeclarationNode', 'ASReturnNode', 'ASIdentifierNode',
    'ASNumberLiteralNode', 'ASStringLiteralNode', 'ASArrayLiteralNode',
    'ASDictionaryLiteralNode', 'ASBlockLiteralNode', 'ASSuperNode',
    # Harness/test classes
    'ASTestCase', 'ASTestRunner', 'ASTestResult', 'ASHarnessController',
    'ASHarnessWindowController',
}


def find_bridgesupport_file(search_paths, framework):
    """Find the .bridgesupport file for a framework in the search paths."""
    filename = framework + '.bridgesupport'
    for base in search_paths:
        candidates = [
            # Direct: /System/Library/BridgeSupport/Foundation.bridgesupport
            os.path.join(base, filename),
            # Framework bundle (SDK style):
            #   <base>/Foundation.framework/BridgeSupport/Foundation.bridgesupport
            os.path.join(base, framework + '.framework', 'BridgeSupport', filename),
            # Framework bundle (macOS runtime style):
            #   <base>/Foundation.framework/Versions/A/Resources/BridgeSupport/...
            os.path.join(base, framework + '.framework', 'Versions', 'A',
                         'Resources', 'BridgeSupport', filename),
            os.path.join(base, framework + '.framework', 'Versions', 'C',
                         'Resources', 'BridgeSupport', filename),
        ]
        for path in candidates:
            if os.path.isfile(path):
                return path
    return None


def extract_framework_references(source, search_paths):
    """Find all AS<FrameworkName> references that have a .bridgesupport file.

    Returns a dict mapping framework name -> .bridgesupport file path.
    """
    frameworks = {}
    for match in re.finditer(r'\bAS([A-Z]\w+)\b', source):
        name = match.group(1)
        full_name = 'AS' + name
        if full_name in APPSCRIPT_RUNTIME_CLASSES:
            continue
        if name in frameworks:
            continue
        path = find_bridgesupport_file(search_paths, name)
        if path is not None:
            frameworks[name] = path
    return frameworks


def extract_symbol_references(source, framework):
    """Find all symbols referenced via AS<Framework> in appscript source."""
    symbols = set()
    pattern = r'\[AS' + re.escape(framework) + r'\s+(\w+)'
    for match in re.finditer(pattern, source):
        symbols.add(match.group(1))
    return symbols


def extract_class_references(source):
    """Find all class names referenced in appscript source."""
    classes = set()
    for match in re.finditer(r'\[@"(\w+)"\s+as_class\]', source):
        classes.add(match.group(1))
    for match in re.finditer(r'@class\s+\w+\s*:\s*(\w+)', source):
        classes.add(match.group(1))
    return classes


def extract_protocol_references(source):
    """Find all protocol names referenced in appscript source."""
    protocols = set()
    for match in re.finditer(r'\[@"(\w+)"\s+as_protocol\]', source):
        protocols.add(match.group(1))
    for match in re.finditer(r'@class\s+\w+\s*:\s*\w+\s*<([^>]+)>', source):
        for p in match.group(1).split(','):
            protocols.add(p.strip())
    return protocols


def filter_bridgesupport(input_path, output_path, symbols, classes, protocols):
    """Filter a .bridgesupport XML file to keep only referenced symbols."""
    tree = ET.parse(input_path)
    root = tree.getroot()

    kept = {'function': 0, 'constant': 0, 'enum': 0, 'class': 0, 'struct': 0}
    total = {'function': 0, 'constant': 0, 'enum': 0}

    for elem in list(root):
        tag = elem.tag

        if tag in ('function', 'constant', 'enum'):
            total[tag] += 1
            name = elem.get('name', '')
            if name in symbols:
                kept[tag] += 1
            else:
                root.remove(elem)

        elif tag == 'class':
            name = elem.get('name', '')
            if name in classes:
                kept['class'] += 1
            else:
                root.remove(elem)

        elif tag == 'struct':
            kept['struct'] += 1
            # Always keep structs — small and referenced indirectly

        elif tag == 'informal_protocol':
            name = elem.get('name', '')
            if name not in protocols:
                root.remove(elem)

        # depends_on and other elements are always kept

    tree.write(output_path, encoding='UTF-8', xml_declaration=True)
    return kept, total


def main():
    parser = argparse.ArgumentParser(
        description='Tree-shake BridgeSupport files for appscript projects')
    parser.add_argument('--output-dir', required=True,
                        help='Directory to write filtered .bridgesupport files')
    parser.add_argument('--search-path', action='append', required=True,
                        help='Directory to search for .bridgesupport files')
    parser.add_argument('--scripts', nargs='+', required=True,
                        help='.appscript source files to scan')
    parser.add_argument('--verbose', '-v', action='store_true',
                        help='Print detailed filtering statistics')
    args = parser.parse_args()

    # Read all script sources
    all_source = ''
    for script_path in args.scripts:
        try:
            with open(script_path, 'r') as f:
                all_source += f.read() + '\n'
        except IOError as e:
            print(f'warning: cannot read {script_path}: {e}', file=sys.stderr)

    if not all_source.strip():
        print('No appscript source found — skipping BridgeSupport bundling.')
        return 0

    # Extract references (framework detection checks filesystem)
    frameworks = extract_framework_references(all_source, args.search_path)
    classes = extract_class_references(all_source)
    protocols = extract_protocol_references(all_source)

    if args.verbose:
        print(f'Frameworks with .bridgesupport found: {sorted(frameworks.keys())}')
        print(f'Classes referenced: {sorted(classes)}')
        print(f'Protocols referenced: {sorted(protocols)}')

    if not frameworks:
        print('No BridgeSupport frameworks referenced — skipping.')
        return 0

    os.makedirs(args.output_dir, exist_ok=True)

    for framework in sorted(frameworks.keys()):
        bs_path = frameworks[framework]
        symbols = extract_symbol_references(all_source, framework)

        if args.verbose:
            print(f'\n{framework}: {len(symbols)} symbols: {sorted(symbols)}')

        output_path = os.path.join(args.output_dir, framework + '.bridgesupport')
        kept, total = filter_bridgesupport(bs_path, output_path, symbols,
                                           classes, protocols)

        orig_size = os.path.getsize(bs_path)
        new_size = os.path.getsize(output_path)
        reduction = (1 - new_size / orig_size) * 100 if orig_size > 0 else 0

        print(f'{framework}: {orig_size:,} → {new_size:,} bytes '
              f'({reduction:.1f}% reduction)')

        if args.verbose:
            for tag in ('function', 'constant', 'enum'):
                if total[tag] > 0:
                    print(f'  {tag}s: {kept[tag]}/{total[tag]}')
            print(f'  classes: {kept["class"]}, structs: {kept["struct"]}')

    return 0


if __name__ == '__main__':
    sys.exit(main())
