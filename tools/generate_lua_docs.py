#!/usr/bin/env python3
"""
Lua API Documentation Generator for ezOS

Generates two documentation sets:
1. Development docs (docs/api/) - API reference for developers
2. User docs (docs/manual/) - Shell guide with settings reference

## C++ Binding Documentation

Module descriptions are documented at the top of each binding file:

    // @module ez.display
    // @brief Display drawing and rendering functions
    // @description
    // The display module provides all 2D drawing primitives and text rendering
    // for the 320x240 LCD. All drawing is double-buffered.
    // @end

Function docs use the following format:

    // @lua ez.module.function_name(arg1, arg2) -> return_type
    // @brief Short description of the function
    // @description Longer multi-line description
    // @param arg1 Description of first argument
    // @param arg2 Description of second argument
    // @return Description of return value
    // @since 0.2.0
    // @deprecated Use other_function() instead
    // @see other_function
    // @example
    // local result = ez.module.function_name("hello", 42)
    // @end

Bus messages are documented with:

    // @bus topic/name
    // @brief Short description
    // @description When this event is posted
    // @payload { field: type, ... } or "string description"
    // @example
    // ez.bus.subscribe("topic/name", function(data) ... end)
    // @end

## Lua Settings Documentation

Settings are parsed from data/scripts/ui/screens/settings_category.lua.
Each setting has a `desc` field for documentation:

    {name = "wifi_enabled", label = "WiFi Radio", type = "toggle",
     desc = "Enable or disable the WiFi radio..."},
"""

import re
import sys

import manual_toc
from pathlib import Path
from dataclasses import dataclass, field
from typing import List, Dict, Optional, Set, Tuple

# Configuration
BINDING_DIRS = [
    'lua/bindings',           # Main bindings
    'hardware',               # Hardware-level bindings (if any)
]

# Functions to exclude from documentation
EXCLUDED_FUNCTIONS: Set[str] = set()

@dataclass
class LuaParam:
    name: str
    description: str

@dataclass
class LuaFunction:
    module: str
    name: str
    signature: str
    brief: str = ""
    description: str = ""
    params: List[LuaParam] = field(default_factory=list)
    returns: str = ""
    example: str = ""
    since: str = ""
    deprecated: str = ""
    see_also: List[str] = field(default_factory=list)
    source_file: str = ""
    line_number: int = 0

    @property
    def fqn(self) -> str:
        """Return fully qualified name like module.function"""
        return f"{self.module}.{self.name}"

    @property
    def anchor(self) -> str:
        """Return HTML anchor ID"""
        return f"{self.module}-{self.name}".lower()

    @property
    def is_deprecated(self) -> bool:
        return bool(self.deprecated)

@dataclass
class BusMessage:
    topic: str
    brief: str = ""
    description: str = ""
    payload: str = ""
    example: str = ""
    source_file: str = ""
    see_also: List[str] = field(default_factory=list)

    @property
    def anchor(self) -> str:
        return f"bus-{self.topic.replace('/', '-')}".lower()

    @property
    def related_module(self) -> str:
        """Get the module name from the source file."""
        if self.source_file:
            return self.source_file.lower().replace('_bindings.cpp', '').replace('_bindings.h', '')
        return ""

@dataclass
class ModuleInfo:
    """Module-level documentation parsed from @module tags."""
    name: str
    brief: str = ""
    description: str = ""

@dataclass
class LuaModule:
    name: str
    brief: str = ""
    description: str = ""
    functions: List[LuaFunction] = field(default_factory=list)

@dataclass
class Setting:
    """A single setting parsed from Lua settings file."""
    name: str
    label: str
    setting_type: str
    default_value: str
    description: str = ""
    options: List[str] = field(default_factory=list)
    min_val: Optional[str] = None
    max_val: Optional[str] = None
    suffix: str = ""

@dataclass
class SettingsCategory:
    """A category of settings."""
    key: str
    title: str
    description: str = ""
    settings: List[Setting] = field(default_factory=list)

@dataclass
class MenuItem:
    """A single entry inside a main-menu tab."""
    label: str          # entry `title` field
    description: str    # entry `subtitle` field
    target: str = ""    # "mod:foo.bar" / "screen:$screens/..." / "action"

@dataclass
class MenuCategory:
    """A tab on the main menu (Chat, Apps, Tools, ...)."""
    id: str
    label: str          # short label shown in the tab strip
    title: str          # heading text used inside that tab
    entries: List[MenuItem] = field(default_factory=list)

def parse_binding_file(filepath: Path) -> Tuple[List[LuaFunction], List[BusMessage], List[ModuleInfo]]:
    """Parse a C++ binding file for Lua documentation comments."""
    functions = []
    bus_messages = []
    module_infos = []

    with open(filepath, 'r') as f:
        content = f.read()
        lines = content.split('\n')

    # Find line numbers for doc blocks
    def find_line_number(pos: int) -> int:
        return content[:pos].count('\n') + 1

    # Pattern for module doc blocks
    module_pattern = re.compile(
        r'// @module\s+(.+?)\s*\n'
        r'((?://.*\n)*)',
        re.MULTILINE
    )

    # Pattern for function doc blocks
    func_pattern = re.compile(
        r'// @lua\s+(.+?)\s*\n'
        r'((?://.*\n)*)',
        re.MULTILINE
    )

    # Pattern for bus message doc blocks
    bus_pattern = re.compile(
        r'// @bus\s+(.+?)\s*\n'
        r'((?://.*\n)*)',
        re.MULTILINE
    )

    # Parse all module docs
    for module_match in module_pattern.finditer(content):
        module_name = module_match.group(1).strip()
        # Remove ez. prefix if present
        if module_name.startswith('ez.'):
            module_name = module_name[3:]
        doc_block = module_match.group(2)
        module_info = ModuleInfo(name=module_name)
        parse_module_doc_block(doc_block, module_info)
        module_infos.append(module_info)

    # Parse function docs
    for match in func_pattern.finditer(content):
        signature = match.group(1).strip()
        doc_block = match.group(2)
        line_num = find_line_number(match.start())

        # Parse module and function name from signature
        sig_match = re.match(r'(?:(\w+)\.)?(\w+)\.(\w+)\((.*?)\)(?:\s*->\s*(.+))?', signature)
        if sig_match:
            module = sig_match.group(2)
            name = sig_match.group(3)
        else:
            sig_match = re.match(r'(\w+):(\w+)\((.*?)\)(?:\s*->\s*(.+))?', signature)
            if sig_match:
                module = sig_match.group(1)
                name = sig_match.group(2)
            else:
                sig_match = re.match(r'(\w+)\((.*?)\)(?:\s*->\s*(.+))?', signature)
                if sig_match:
                    module = "global"
                    name = sig_match.group(1)
                else:
                    continue

        if name in EXCLUDED_FUNCTIONS:
            continue

        func = LuaFunction(
            module=module,
            name=name,
            signature=signature,
            source_file=filepath.name,
            line_number=line_num
        )

        # Parse doc block
        parse_doc_block(doc_block, func)
        functions.append(func)

    # Parse bus message docs
    for match in bus_pattern.finditer(content):
        topic = match.group(1).strip()
        doc_block = match.group(2)

        bus_msg = BusMessage(topic=topic, source_file=filepath.name)
        parse_bus_doc_block(doc_block, bus_msg)
        bus_messages.append(bus_msg)

    return functions, bus_messages, module_infos

def parse_module_doc_block(doc_block: str, module_info: ModuleInfo):
    """Parse module documentation block."""
    in_description = False
    description_lines = []

    for line in doc_block.split('\n'):
        line = line.strip()
        if not line.startswith('//'):
            continue
        line = line[2:].strip()

        if line.startswith('@brief'):
            in_description = False
            module_info.brief = line[6:].strip()
        elif line.startswith('@description'):
            in_description = True
            content = line[12:].strip()
            if content:
                description_lines.append(content)
        elif line.startswith('@end'):
            in_description = False
        elif line.startswith('@'):
            in_description = False
        elif in_description:
            description_lines.append(line)
        elif not module_info.brief and line:
            # First non-tag line is the brief
            module_info.brief = line

    if description_lines:
        module_info.description = '\n'.join(description_lines)

def parse_doc_block(doc_block: str, func: LuaFunction):
    """Parse documentation block and populate function object."""
    in_example = False
    in_description = False
    example_lines = []
    description_lines = []

    for line in doc_block.split('\n'):
        line = line.strip()
        if not line.startswith('//'):
            continue
        line = line[2:].strip()

        if line.startswith('@brief'):
            in_description = False
            func.brief = line[6:].strip()
        elif line.startswith('@description'):
            in_description = True
            content = line[12:].strip()
            if content:
                description_lines.append(content)
        elif line.startswith('@param'):
            in_description = False
            param_match = re.match(r'@param\s+(\w+)\s+(.*)', line)
            if param_match:
                func.params.append(LuaParam(
                    name=param_match.group(1),
                    description=param_match.group(2)
                ))
        elif line.startswith('@return'):
            in_description = False
            func.returns = line[7:].strip()
        elif line.startswith('@since'):
            in_description = False
            func.since = line[6:].strip()
        elif line.startswith('@deprecated'):
            in_description = False
            func.deprecated = line[11:].strip()
        elif line.startswith('@see'):
            in_description = False
            refs = line[4:].strip().split(',')
            func.see_also.extend([r.strip() for r in refs if r.strip()])
        elif line.startswith('@example'):
            in_description = False
            in_example = True
        elif line.startswith('@end'):
            in_example = False
            func.example = '\n'.join(example_lines)
        elif line.startswith('@'):
            in_description = False
        elif in_example:
            example_lines.append(line)
        elif in_description:
            description_lines.append(line)

    if description_lines:
        func.description = '\n'.join(description_lines)

def parse_bus_doc_block(doc_block: str, bus_msg: BusMessage):
    """Parse bus message documentation block."""
    in_example = False
    in_description = False
    example_lines = []
    description_lines = []

    for line in doc_block.split('\n'):
        line = line.strip()
        if not line.startswith('//'):
            continue
        line = line[2:].strip()

        if line.startswith('@brief'):
            in_description = False
            bus_msg.brief = line[6:].strip()
        elif line.startswith('@description'):
            in_description = True
            content = line[12:].strip()
            if content:
                description_lines.append(content)
        elif line.startswith('@payload'):
            in_description = False
            bus_msg.payload = line[8:].strip()
        elif line.startswith('@see'):
            in_description = False
            refs = line[4:].strip().split(',')
            bus_msg.see_also.extend([r.strip() for r in refs if r.strip()])
        elif line.startswith('@example'):
            in_description = False
            in_example = True
        elif line.startswith('@end'):
            in_example = False
            bus_msg.example = '\n'.join(example_lines)
        elif line.startswith('@'):
            in_description = False
        elif in_example:
            example_lines.append(line)
        elif in_description:
            description_lines.append(line)

    if description_lines:
        bus_msg.description = '\n'.join(description_lines)

def find_binding_files(src_dir: Path) -> List[Path]:
    """Find all Lua binding C++ files in configured directories."""
    files = []
    for subdir in BINDING_DIRS:
        binding_path = src_dir / subdir
        if binding_path.exists():
            files.extend(binding_path.glob('*_bindings.cpp'))
            files.extend(binding_path.glob('*_bindings.h'))
    return sorted(set(files))

def format_markdown_table(headers: List[str], rows: List[List[str]], min_width: int = 3) -> str:
    """Format a markdown table with aligned columns.

    Args:
        headers: Column header strings
        rows: List of rows, each row is a list of cell strings
        min_width: Minimum column width

    Returns:
        Formatted markdown table string
    """
    rows = [[cell.replace("|", r"\|") for cell in row] for row in rows]
    # Calculate column widths
    col_widths = [max(min_width, len(h)) for h in headers]
    for row in rows:
        for i, cell in enumerate(row):
            if i < len(col_widths):
                col_widths[i] = max(col_widths[i], len(cell))

    # Build header row
    header_cells = [h.ljust(col_widths[i]) for i, h in enumerate(headers)]
    header_line = "| " + " | ".join(header_cells) + " |"

    # Build separator row
    sep_cells = ["-" * col_widths[i] for i in range(len(headers))]
    sep_line = "|-" + "-|-".join(sep_cells) + "-|"

    # Build data rows
    data_lines = []
    for row in rows:
        # Pad row to match header count
        padded_row = row + [""] * (len(headers) - len(row))
        cells = [cell.ljust(col_widths[i]) for i, cell in enumerate(padded_row[:len(headers)])]
        data_lines.append("| " + " | ".join(cells) + " |")

    return "\n".join([header_line, sep_line] + data_lines)

def parse_settings_file(filepath: Path) -> List[SettingsCategory]:
    """Parse the prefs registry (lua/services/prefs_registry.lua).

    Each registry entry looks like::

        { key = "screen_bright", type = "int32", default = 200,
          min = 10, max = 255,
          description = "LCD backlight brightness (10-255)" },

    Section comments (``-- ---- Display ----``) inside the ENTRIES
    table break the flat list into named categories.
    """
    categories: List[SettingsCategory] = []

    with open(filepath, 'r') as f:
        content = f.read()

    entries_marker = re.search(r'\bENTRIES\s*=\s*', content)
    if not entries_marker:
        return categories

    open_i, close_i = _lua_balanced_block(content, entries_marker.end())
    if open_i == -1:
        return categories

    body = content[open_i + 1:close_i]

    # Walk the body in lockstep, recognising "-- ---- Name ----" section
    # headers and {...} entry blocks. Anything not in a category yet goes
    # into an "Uncategorised" bucket.
    current = SettingsCategory(key="general", title="General", description="")
    i = 0
    seen_first_section = False

    section_re = re.compile(r'^[ \t]*--\s*---+\s*([^\-\n]+?)\s*-+\s*$', re.MULTILINE)

    while i < len(body):
        # Look for the next section header or entry brace, whichever comes first.
        section_match = section_re.search(body, i)
        brace = body.find('{', i)
        if brace == -1 and not section_match:
            break

        if section_match and (brace == -1 or section_match.start() < brace):
            # Flush current category if non-empty before starting a new one.
            if current.settings or seen_first_section:
                if current.settings:
                    categories.append(current)
            title = section_match.group(1).strip().rstrip('-').strip()
            current = SettingsCategory(
                key=_slug(title),
                title=title,
                description="",
            )
            seen_first_section = True
            i = section_match.end()
            continue

        # Found an entry; balance its braces (this also skips comments
        # cleanly so nested function bodies wouldn't trip us up if any
        # registry entries grow them later).
        e_open, e_close = _lua_balanced_block(body, brace)
        if e_open == -1:
            break
        entry_block = body[e_open + 1:e_close]
        i = e_close + 1

        key_m  = re.search(r'\bkey\s*=\s*"([^"]+)"', entry_block)
        if not key_m:
            continue
        type_m = re.search(r'\btype\s*=\s*"([^"]+)"', entry_block)
        desc_m = re.search(r'\bdescription\s*=\s*"([^"]*)"', entry_block)
        min_m  = re.search(r'\bmin\s*=\s*(-?\d+)', entry_block)
        max_m  = re.search(r'\bmax\s*=\s*(-?\d+)', entry_block)

        # Default may be a string ("foo"), number (200), or boolean.
        default_str = ""
        default_str_m = re.search(r'\bdefault\s*=\s*"([^"]*)"', entry_block)
        if default_str_m:
            default_str = default_str_m.group(1)
        else:
            default_num_m = re.search(r'\bdefault\s*=\s*([^,\n}]+)', entry_block)
            if default_num_m:
                default_str = default_num_m.group(1).strip()

        options: List[str] = []
        opt_m = re.search(r'\boptions\s*=\s*', entry_block)
        if opt_m:
            o_open, o_close = _lua_balanced_block(entry_block, opt_m.end())
            if o_open != -1:
                options = re.findall(r'"([^"]+)"', entry_block[o_open + 1:o_close])

        current.settings.append(Setting(
            name=key_m.group(1),
            label=key_m.group(1),  # NVS key is the canonical "label" here
            setting_type=type_m.group(1) if type_m else "",
            default_value=default_str,
            description=(desc_m.group(1) if desc_m else ""),
            options=options,
            min_val=(min_m.group(1) if min_m else None),
            max_val=(max_m.group(1) if max_m else None),
            suffix="",
        ))

    if current.settings:
        categories.append(current)

    return categories


def _slug(text: str) -> str:
    return re.sub(r'[^a-z0-9]+', '-', text.lower()).strip('-') or 'general'


def _lua_balanced_block(text: str, start: int) -> Tuple[int, int]:
    """Return (open_index, close_index) of the Lua table that starts with a
    `{` at or after `start`, balancing nested braces and ignoring braces
    inside strings or comments.

    Handles Lua line comments (`-- ...`) and long comments (`--[[ ... ]]`)
    -- without that, quote characters or braces inside comments throw the
    balance count off and the function never converges.
    """
    depth = 0
    in_str = None  # quote char if inside a string, else None
    i = start
    open_idx = -1
    while i < len(text):
        c = text[i]
        # Comment handling (only outside strings)
        if not in_str and c == '-' and i + 1 < len(text) and text[i + 1] == '-':
            # Long comment: --[[ ... ]]
            if text.startswith('--[[', i):
                end = text.find(']]', i + 4)
                if end == -1:
                    return -1, -1
                i = end + 2
                continue
            # Line comment: skip to end of line
            nl = text.find('\n', i)
            if nl == -1:
                return -1, -1
            i = nl + 1
            continue
        if in_str:
            if c == '\\' and i + 1 < len(text):
                i += 2
                continue
            if c == in_str:
                in_str = None
        elif c in ('"', "'"):
            in_str = c
        elif c == '{':
            if depth == 0:
                open_idx = i
            depth += 1
        elif c == '}':
            depth -= 1
            if depth == 0:
                return open_idx, i
        i += 1
    return -1, -1

def _split_lua_entries(body: str) -> List[str]:
    """Split a Lua array body into top-level `{ ... }` entries."""
    entries = []
    i = 0
    while i < len(body):
        # find the next `{`
        brace = body.find('{', i)
        if brace == -1:
            break
        open_i, close_i = _lua_balanced_block(body, brace)
        if open_i == -1:
            break
        entries.append(body[open_i + 1:close_i])
        i = close_i + 1
    return entries

def parse_menu_file(filepath: Path) -> List[MenuCategory]:
    """Parse the categorised main menu from lua/screens/menu.lua.

    The expected source shape is::

        local ALL_CATEGORIES = {
            { id = "comm", label = "Chat", title = "Chat",
              entries = {
                { section = "CONNECTIONS" },
                { title = "Messages", subtitle = "...",
                  icon = "mail", screen = "$screens/chat/messages.lua" },
                ...
              } },
            ...
        }

    The table literal is the assignment that is directly followed by `{`.
    Later lines such as `local CATEGORIES = ALL_CATEGORIES` (the copy that
    hides developer tabs at run time) are not table literals and are
    skipped. Entries with only a `section` field are group labels inside a
    tab, not screens.
    """
    categories: List[MenuCategory] = []

    with open(filepath, 'r') as f:
        content = f.read()

    cat_marker = re.search(r'\b(?:ALL_)?CATEGORIES\s*=\s*(?=\{)', content)
    if not cat_marker:
        return categories

    open_i, close_i = _lua_balanced_block(content, cat_marker.end())
    if open_i == -1:
        return categories

    categories_body = content[open_i + 1:close_i]
    cat_blocks = _split_lua_entries(categories_body)

    for cat_block in cat_blocks:
        id_m    = re.search(r'\bid\s*=\s*"([^"]+)"', cat_block)
        label_m = re.search(r'\blabel\s*=\s*"([^"]+)"', cat_block)
        title_m = re.search(r'\btitle\s*=\s*"([^"]+)"', cat_block)
        entries_m = re.search(r'\bentries\s*=\s*', cat_block)
        if not (id_m and label_m and entries_m):
            continue

        e_open, e_close = _lua_balanced_block(cat_block, entries_m.end())
        if e_open == -1:
            continue

        category = MenuCategory(
            id=id_m.group(1),
            label=label_m.group(1),
            title=(title_m.group(1) if title_m else label_m.group(1)),
        )

        entry_blocks = _split_lua_entries(cat_block[e_open + 1:e_close])
        for entry_block in entry_blocks:
            t_m  = re.search(r'\btitle\s*=\s*"([^"]+)"', entry_block)
            s_m  = re.search(r'\bsubtitle\s*=\s*"([^"]+)"', entry_block)
            mod_m    = re.search(r'\bmod\s*=\s*"([^"]+)"', entry_block)
            scr_m    = re.search(r'\bscreen\s*=\s*"([^"]+)"', entry_block)
            pkg_m    = re.search(r'\bmoved_pkg\s*=\s*"([^"]+)"', entry_block)
            action_m = re.search(r'\baction\s*=\s*function', entry_block)

            if not t_m:
                continue
            target = ""
            if mod_m:
                target = f"mod:{mod_m.group(1)}"
            elif scr_m:
                target = f"screen:{scr_m.group(1)}"
            elif pkg_m:
                target = f"package:{pkg_m.group(1)}"
            elif action_m:
                target = "action"

            category.entries.append(MenuItem(
                label=t_m.group(1),
                description=(s_m.group(1) if s_m else ""),
                target=target,
            ))

        if category.entries:
            categories.append(category)

    return categories

def group_by_module(functions: List[LuaFunction], module_infos: Optional[Dict[str, ModuleInfo]] = None) -> Dict[str, LuaModule]:
    """Group functions by their module and apply module descriptions."""
    modules: Dict[str, LuaModule] = {}
    module_infos = module_infos or {}

    for func in functions:
        if func.module not in modules:
            # Get module info if available
            info = module_infos.get(func.module)
            modules[func.module] = LuaModule(
                name=func.module,
                brief=info.brief if info else "",
                description=info.description if info else ""
            )
        modules[func.module].functions.append(func)

    return modules

def create_function_index(functions: List[LuaFunction]) -> Dict[str, LuaFunction]:
    """Create an index of functions by their various names for cross-referencing."""
    index = {}
    for func in functions:
        # Index by full qualified name
        index[func.fqn] = func
        # Index by just function name
        index[func.name] = func
        # Index by name with () suffix
        index[f"{func.name}()"] = func
        index[f"{func.fqn}()"] = func
    return index

def create_bus_message_index(bus_messages: List[BusMessage]) -> Dict[str, BusMessage]:
    """Create an index of bus messages by their topic for cross-referencing."""
    index = {}
    for msg in bus_messages:
        # Index by full topic
        index[msg.topic] = msg
        # Index by topic with "bus:" prefix for explicit references
        index[f"bus:{msg.topic}"] = msg
        # Also index by just the last part of topic (e.g., "received" for "message/received")
        if '/' in msg.topic:
            short_name = msg.topic.split('/')[-1]
            # Only use short name if it doesn't conflict
            if short_name not in index:
                index[short_name] = msg
    return index

def linkify_markdown(text: str, func_index: Dict[str, LuaFunction], modules: Dict[str, LuaModule],
                     bus_index: Dict[str, BusMessage] = None,
                     current_module: Optional[str] = None) -> str:
    """Convert function/module references in text to markdown links."""
    bus_index = bus_index or {}

    # Pattern to find function references like function_name() or module.function()
    pattern = r'\b((?:ez\.)?(?:\w+\.)*\w+)\(\)'

    def replace_ref(match):
        ref = match.group(1)
        # Remove ez. prefix for lookup
        lookup = ref.replace('ez.', '')

        if lookup in func_index:
            func = func_index[lookup]
            # Link within same module uses anchor, different module uses relative path
            if current_module and func.module == current_module:
                return f'[`{match.group(0)}`](#{func.name.lower()})'
            else:
                return f'[`{match.group(0)}`](../{func.module}/#{func.name.lower()})'
        # Check if it's a module reference (without function)
        elif lookup in modules:
            return f'[`ez.{lookup}`](../{lookup}/)'
        return match.group(0)

    return re.sub(pattern, replace_ref, text)

def format_see_also_markdown(see_also: List[str], func_index: Dict[str, LuaFunction],
                             bus_index: Dict[str, BusMessage], modules: Dict[str, LuaModule],
                             current_module: str = "") -> str:
    """Format see_also list as markdown links."""
    links = []
    for ref in see_also:
        ref = ref.strip()
        # Check if it's a bus message reference (with or without "bus:" prefix)
        bus_ref = ref[4:] if ref.startswith("bus:") else ref
        if bus_ref in bus_index:
            msg = bus_index[bus_ref]
            # Link to bus message in the _messages section or same page if in module
            if current_module:
                links.append(f"[`{msg.topic}`](../_messages/#{msg.anchor})")
            else:
                links.append(f"[`{msg.topic}`](#{msg.anchor})")
        # Check if it's a function reference
        elif ref.replace('()', '') in func_index or ref in func_index:
            lookup = ref.replace('()', '').replace('ez.', '')
            if lookup in func_index:
                func = func_index[lookup]
                display = f"`{func.name}()`"
                if current_module and func.module == current_module:
                    links.append(f"[{display}](#{func.name.lower()})")
                else:
                    links.append(f"[{display}](../{func.module}/#{func.name.lower()})")
            else:
                links.append(f"`{ref}`")
        else:
            links.append(f"`{ref}`")
    return ', '.join(links)

def generate_module_markdown(module: LuaModule, bus_messages: List[BusMessage],
                             func_index: Dict[str, LuaFunction] = None,
                             bus_index: Dict[str, BusMessage] = None,
                             modules: Dict[str, LuaModule] = None) -> str:
    """Generate markdown documentation for a single module."""
    func_index = func_index or {}
    bus_index = bus_index or {}
    modules = modules or {}

    def linkify(text: str) -> str:
        if func_index and modules:
            return linkify_markdown(text, func_index, modules, bus_index, module.name)
        return text

    lines = [
        f"# ez.{module.name}",
        "",
    ]

    if module.brief:
        lines.extend([f"**{module.brief}**", ""])

    if module.description:
        lines.extend([linkify(' '.join(module.description.split())), ""])

    # Quick reference for this module
    lines.extend([
        "## Functions",
        "",
    ])

    func_rows = []
    for func in sorted(module.functions, key=lambda f: f.name):
        deprecated = " *(deprecated)*" if func.is_deprecated else ""
        func_rows.append([f"[`{func.name}`](#{func.name.lower()}){deprecated}", func.brief])

    lines.append(format_markdown_table(["Function", "Description"], func_rows))
    lines.extend(["", "---", ""])

    # Function details
    for func in sorted(module.functions, key=lambda f: f.name):
        badges = []
        if func.since:
            badges.append(f"*Since {func.since}*")
        if func.is_deprecated:
            badges.append("**DEPRECATED**")

        lines.extend([
            f"## {func.name}",
            "",
            f"```lua",
            f"{func.signature}",
            f"```",
            ""
        ])

        if badges:
            lines.append(" ".join(badges))
            lines.append("")

        if func.is_deprecated and func.deprecated:
            lines.append(f"> ⚠️ **Deprecated:** {linkify(func.deprecated)}")
            lines.append("")

        if func.brief:
            lines.extend([linkify(func.brief), ""])

        if func.description:
            lines.extend([linkify(' '.join(func.description.split())), ""])

        if func.params:
            lines.append("**Parameters:**")
            lines.append("")
            for param in func.params:
                lines.append(f"- `{param.name}` - {param.description}")
            lines.append("")

        if func.returns:
            lines.extend([f"**Returns:** {func.returns}", ""])

        if func.see_also:
            see_md = format_see_also_markdown(func.see_also, func_index, bus_index, modules, module.name)
            lines.append(f"**See also:** {see_md}")
            lines.append("")

        if func.example:
            lines.extend([
                "**Example:**",
                "```lua",
                func.example,
                "```",
                ""
            ])

    # Bus messages for this module
    module_bus_msgs = [m for m in bus_messages if m.related_module == module.name]
    if module_bus_msgs:
        lines.extend(["---", "", "## Bus Messages", ""])
        for msg in sorted(module_bus_msgs, key=lambda m: m.topic):
            lines.extend([f"### {msg.topic}", ""])
            if msg.brief:
                lines.extend([msg.brief, ""])
            if msg.description:
                lines.extend([' '.join(msg.description.split()), ""])
            if msg.payload:
                lines.append(f"**Payload:** `{msg.payload}`")
                lines.append("")
            if msg.see_also:
                see_md = format_see_also_markdown(msg.see_also, func_index, bus_index, modules, module.name)
                lines.append(f"**See also:** {see_md}")
                lines.append("")
            if msg.example:
                lines.extend([
                    "**Example:**",
                    "```lua",
                    msg.example,
                    "```",
                    ""
                ])

    return '\n'.join(lines)

def generate_index_markdown(modules: Dict[str, LuaModule], bus_messages: List[BusMessage]) -> str:
    """Generate index markdown with links to module pages."""
    total_funcs = sum(len(m.functions) for m in modules.values())

    lines = [
        "[← ezOS Manual](../manual/)",
        "",
        "# ezOS Lua API Reference",
        "",
        f"> {len(modules)} modules, {total_funcs} functions",
        "",
        "## Modules",
        "",
    ]

    # Build module table with aligned columns
    module_rows = []
    for name in sorted(modules.keys()):
        module = modules[name]
        brief = module.brief if module.brief else ""
        module_rows.append([f"[ez.{name}](./{name}/)", brief, str(len(module.functions))])

    lines.append(format_markdown_table(["Module", "Description", "Functions"], module_rows))

    lines.extend(["", "---", ""])

    # Introduction content (markdown version)
    lines.extend([
        "## Getting Started",
        "",
        "### Memory Model",
        "",
        "- **Lua allocations use PSRAM** — The Lua VM allocates from the 8MB PSRAM",
        "- **Strings are immutable** — Each operation creates a new string; avoid concatenation in loops",
        "- **Tables use memory** — Empty tables take ~40 bytes; reuse tables in performance-critical code",
        "- **Garbage collection** — Runs automatically, or trigger with `ez.system.gc()`",
        "",
        "### Coroutines and Yielding",
        "",
        "Some APIs yield while doing asynchronous work. Call yielding APIs inside a coroutine:",
        "",
        "```lua",
        "spawn(function()",
        '    local data = load_module("/scripts/heavy_module.lua")',
        "    process(data)",
        "end)",
        "```",
        "",
        "### Error Handling",
        "",
        "Check return values: many functions return `nil` on failure rather than throwing.",
        "",
        "```lua",
        'local file = ez.storage.read_file("/path")',
        "if not file then",
        '    print("Failed to read file")',
        "    return",
        "end",
        "```",
        "",
        "### Coordinate Systems",
        "",
        "Pixel coordinates start at (0, 0) in the top-left corner of the 320 x 240 display.",
        "Text-mode APIs may use character cells instead; check the function's parameters.",
        "",
        "### Color Format",
        "",
        "Display functions use **RGB565** format (16-bit color). Use `ez.display.rgb(r, g, b)` to convert:",
        "",
        "```lua",
        "local red = ez.display.colors.RED",
        "local custom = ez.display.rgb(128, 64, 255)",
        "```",
        "",
        "### Best Practices",
        "",
        "1. **Prefer local variables** — Globals are slower and use more memory",
        "2. **Reuse tables** — Clear and reuse instead of creating new ones",
        "3. **Batch drawing** — Draw everything, then call `flush()` once per frame",
        "4. **Unload unused modules** — Use `unload_module()` to free memory",
        "",
    ])

    # Bus messages section
    if bus_messages:
        lines.extend([
            "---",
            "",
            "## Message Bus",
            "",
            "The message bus provides publish/subscribe communication between components.",
            "",
        ])

        bus_rows = []
        for msg in sorted(bus_messages, key=lambda m: m.topic):
            brief = msg.brief if msg.brief else ""
            bus_rows.append([f"`{msg.topic}`", brief])

        lines.append(format_markdown_table(["Topic", "Description"], bus_rows))
        lines.extend(["", "See the [Message Bus Reference](./_messages/) for payloads and examples.", ""])

    return '\n'.join(lines)

def generate_bus_markdown(bus_messages: List[BusMessage], func_index: Dict[str, LuaFunction] = None,
                          bus_index: Dict[str, BusMessage] = None,
                          modules: Dict[str, LuaModule] = None) -> str:
    """Generate markdown for all bus messages."""
    func_index = func_index or {}
    bus_index = bus_index or {}
    modules = modules or {}

    lines = [
        "# Message Bus Reference",
        "",
        "The message bus provides publish/subscribe communication between components.",
        "Use `ez.bus.subscribe()` to listen for events and `ez.bus.post()` to publish them.",
        "",
        "## Topics",
        "",
    ]

    # Group messages by module for better organization
    by_module = {}
    for msg in bus_messages:
        mod = msg.related_module or "other"
        if mod not in by_module:
            by_module[mod] = []
        by_module[mod].append(msg)

    for mod_name in sorted(by_module.keys()):
        mod_msgs = by_module[mod_name]
        # Add module header with link
        if mod_name in modules:
            lines.extend([f"### ez.{mod_name}", ""])
            lines.append(f"*From module [`ez.{mod_name}`](../{mod_name}/)*")
            lines.append("")
        else:
            lines.extend([f"### {mod_name}", ""])

        for msg in sorted(mod_msgs, key=lambda m: m.topic):
            lines.extend([f"#### {msg.topic}", ""])
            if msg.brief:
                lines.extend([f"**{msg.brief}**", ""])
            if msg.description:
                lines.extend([' '.join(msg.description.split()), ""])
            if msg.payload:
                lines.append(f"**Payload:** `{msg.payload}`")
                lines.append("")
            if msg.see_also:
                see_md = format_see_also_markdown(msg.see_also, func_index, bus_index, modules, "")
                lines.append(f"**See also:** {see_md}")
                lines.append("")
            if msg.example:
                lines.extend([
                    "**Example:**",
                    "```lua",
                    msg.example,
                    "```",
                    ""
                ])

    return '\n'.join(lines)

def generate_settings_reference(categories: List[SettingsCategory]) -> str:
    """Generate the settings / preferences reference markdown.

    The settings UI is split across multiple screens (Display, WiFi,
    GPS, etc.) -- the canonical list of every NVS pref the firmware
    reads lives in lua/services/prefs_registry.lua. We document each
    registry entry as a "setting" and group them by the section
    comments in that file. Reach the matching editor screen from
    **Menu > Settings > <Screen>**.
    """
    total = sum(len(c.settings) for c in categories)

    lines = [
        "# Settings Reference",
        "",
        f"ezOS has {total} preference keys, grouped here by purpose.",
        "The screens that edit them are on the **Settings** tab of the menu (Display,",
        "Wi-Fi, GPS, Time and so on). With Developer mode on, the **Prefs editor** on",
        "the **Dev** tab shows every key.",
        "",
        "## Categories",
        "",
    ]

    cat_rows = []
    for cat in categories:
        cat_rows.append([f"[{cat.title}](#{cat.key})", str(len(cat.settings)), cat.description or "—"])

    lines.append(format_markdown_table(["Category", "Settings", "Description"], cat_rows))
    lines.extend(["", "---", ""])

    for cat in categories:
        lines.extend([
            f"## {cat.title}",
            "",
        ])
        if cat.description:
            lines.extend([f"*{cat.description}*", ""])

        # Compact per-setting table for at-a-glance scanning. The
        # description is the full sentence the user sees in the editor;
        # min/max/options are spelled out so this page stands on its own
        # without having to cross-reference the source.
        rows = []
        for s in cat.settings:
            range_str = ""
            if s.min_val is not None and s.max_val is not None:
                range_str = f"{s.min_val}..{s.max_val}"
            elif s.options:
                range_str = ", ".join(f"`{o}`" for o in s.options)
            default = s.default_value or ""
            rows.append([f"`{s.name}`", s.setting_type or "—",
                         default or "—", range_str or "—",
                         s.description or "—"])
        lines.append(format_markdown_table(
            ["NVS key", "Type", "Default", "Range / Options", "Description"],
            rows,
        ))
        lines.extend(["", ""])

    return '\n'.join(lines)

def generate_menu_reference(menu_categories: List[MenuCategory]) -> str:
    """Generate the main-menu reference page.

    The menu is laid out as a horizontal tab strip (Chat, Apps,
    Tools, Games, Diagnostics, Settings, Dev) with a vertical list of
    entries underneath. Entries are reached via Left/Right (switch tab), Up/Down (move
    focus) or a first-letter jump, then Enter to open.
    """
    lines = [
        "# Menu Reference",
        "",
        "Press **Alt+M** on the desktop to open the main menu. The menu is",
        "organised into a horizontal tab strip; each tab lists the screens it owns.",
        "",
        "## Navigation",
        "",
        "- **Left** / **Right**: switch between menu tabs",
        "- **Up** / **Down** (or **Trackball**): move focus through the current tab's entries",
        "- **Enter**: open the focused screen",
        "- **A letter**: jump to the next entry in the tab that starts with it",
        "- **Back** (the back-arrow key): return to the desktop",
        "",
        "The Settings tab groups its entries under CONNECTIONS, DEVICE,",
        "PRIVACY AND SECURITY and SYSTEM; Power off is the last entry.",
        "The Diagnostics and Developer tabs are shown only while Developer mode",
        "(Settings tab) is on.",
        "",
        "The current tab and last focused entry are remembered, so re-opening the menu",
        "lands you back where you were.",
        "",
        "---",
        "",
    ]

    # Per-category table: one section per tab, every screen in that tab.
    for cat in menu_categories:
        lines.extend([
            f"## {cat.title}",
            "",
        ])
        rows = []
        for entry in cat.entries:
            target_label = "—"
            if entry.target.startswith("mod:"):
                target_label = f"`{entry.target[4:]}`"
            elif entry.target.startswith("screen:"):
                target_label = f"`{entry.target[7:]}`"
            elif entry.target.startswith("package:"):
                target_label = f"package `{entry.target[8:]}` (installed from the App Store)"
            elif entry.target == "action":
                target_label = "_in-place action_"
            rows.append([entry.label, entry.description or "—", target_label])
        lines.append(format_markdown_table(["Screen", "Description", "Target"], rows))
        lines.extend(["", ""])

    return '\n'.join(lines)

def manual_page_link(page: str) -> str:
    """Link from the manual start page to a page id of the TOC."""
    return f"./{page[:-len('index')]}" if page.endswith("/index") else f"./{page}.md"


def main():
    script_dir = Path(__file__).parent
    project_root = script_dir.parent
    src_dir = project_root / 'src'
    docs_dir = project_root / 'docs' / 'api'
    user_docs_dir = project_root / 'docs' / 'manual'

    print(f"Scanning {src_dir} for Lua bindings...")

    binding_files = find_binding_files(src_dir)
    if not binding_files:
        print("No binding files found!")
        sys.exit(1)

    print(f"Found {len(binding_files)} binding files")

    all_functions = []
    all_bus_messages = []
    all_module_infos: Dict[str, ModuleInfo] = {}

    for filepath in binding_files:
        print(f"  Parsing {filepath.name}...")
        functions, bus_msgs, module_infos = parse_binding_file(filepath)
        all_functions.extend(functions)
        all_bus_messages.extend(bus_msgs)
        for module_info in module_infos:
            all_module_infos[module_info.name] = module_info
        print(f"    Found {len(functions)} functions, {len(bus_msgs)} bus messages")

    if not all_functions:
        print("No documented functions found. Add @lua doc comments to binding files.")
        sys.exit(1)

    modules = group_by_module(all_functions, all_module_infos)
    func_index = create_function_index(all_functions)
    bus_index = create_bus_message_index(all_bus_messages)
    deprecated_count = sum(1 for f in all_functions if f.is_deprecated)

    print(f"\nTotal: {len(all_functions)} functions in {len(modules)} modules")
    print(f"  Deprecated: {deprecated_count}")
    print(f"  Bus messages: {len(all_bus_messages)}")

    # Parse the prefs registry (was data/scripts/ui/screens/settings_category.lua,
    # which doesn't exist any more -- the canonical pref list lives next
    # to the rest of the runtime services now).
    settings_file = project_root / 'lua' / 'services' / 'prefs_registry.lua'
    settings_categories = []
    if settings_file.exists():
        print(f"\nParsing settings from {settings_file.relative_to(project_root)}...")
        settings_categories = parse_settings_file(settings_file)
        total_settings = sum(len(c.settings) for c in settings_categories)
        print(f"  Found {total_settings} settings in {len(settings_categories)} categories")

    # Parse the main menu (lua/screens/menu.lua). Used to be
    # data/scripts/ui/screens/main_menu.lua with a flat shortcut-per-item
    # model; the new menu groups entries into category tabs.
    menu_file = project_root / 'lua' / 'screens' / 'menu.lua'
    print(f"Parsing menu from {menu_file.relative_to(project_root)}...")
    menu_categories = parse_menu_file(menu_file)
    total_menu = sum(len(c.entries) for c in menu_categories)
    print(f"  Found {total_menu} menu entries across {len(menu_categories)} tabs")
    # An empty Menu reference was published for a whole release because the
    # menu table was renamed and the parser found nothing. Stop the build
    # instead of writing an empty page.
    if not menu_categories or total_menu == 0:
        print(f"error: no menu entries parsed from {menu_file.relative_to(project_root)}; "
              "update parse_menu_file() to the table's current shape")
        sys.exit(1)

    # The reading order of the manual. Every hand-written page must be in
    # it exactly once, or it would be missing from the sidebar and from the
    # on-device Help list.
    toc_errors = manual_toc.check(project_root)
    if toc_errors:
        for error in toc_errors:
            print(f"error: manual TOC: {error}")
        sys.exit(1)

    docs_dir.mkdir(parents=True, exist_ok=True)
    user_docs_dir.mkdir(parents=True, exist_ok=True)

    # Markdown is also copied to SD for the device reader. HTML uses one
    # shared renderer; the web template/assets live under tools/docs_site/.
    pages = {}

    written = set()

    def add(path, content, source="tools/generate_lua_docs.py", anchors=None, write=True):
        # write=False: HTML-only page. Hand-written guides already ship in
        # firmware, so copying them into the SD-bound tree would make the
        # on-device Help app list each guide twice.
        if write:
            output = project_root / "docs" / path
            output.parent.mkdir(parents=True, exist_ok=True)
            output.write_text(content, encoding="utf-8")
            written.add(path)
        pages[path] = (content, source, anchors or {})

    add("api/index.md", generate_index_markdown(modules, all_bus_messages))
    from lua_module_docs import module_pages
    for path, (content, source) in module_pages(project_root).items():
        add(path, content, source)
    content, source, anchors = pages["api/index.md"]
    add("api/index.md", content + "\n## Lua modules\n\n- [ezui framework](./ezui/)\n- [Services](./services/)\n- [Engines](./engine/)\n- [Utilities](./util/)\n", source, anchors)
    bus_anchors = {m.topic: m.anchor for m in all_bus_messages}
    for name, module in sorted(modules.items()):
        messages = [m for m in all_bus_messages if m.related_module == name]
        # A module's functions can be spread over several files (ez.storage:
        # storage_bindings.cpp and prefs_bindings.cpp). Link the file named
        # after the module when there is one, else the first function's file.
        source = f"{name}_bindings.cpp"
        if not any(p.name == source for p in binding_files):
            source = next((f.source_file for f in module.functions if f.source_file), "")
        source = next((str(p.relative_to(project_root)) for p in binding_files
                       if p.name == Path(source).name), "tools/generate_lua_docs.py")
        add(f"api/{name}/index.md",
            generate_module_markdown(module, messages, func_index, bus_index, modules),
            source, bus_anchors)
    add("api/_messages/index.md",
        generate_bus_markdown(all_bus_messages, func_index, bus_index, modules),
        anchors=bus_anchors)
    add("manual/menu/index.md", generate_menu_reference(menu_categories), "lua/screens/menu.lua")
    add("manual/settings/index.md", generate_settings_reference(settings_categories),
        "lua/services/prefs_registry.lua", {c.title: c.key for c in settings_categories})
    # Hand-written guides. Those under lua/docs/manual/ also ship in
    # firmware; those under docs/manual-web/ are published on the site only.
    manual_sources = manual_toc.sources(project_root)
    titles = {"menu/index": "Menu reference", "settings/index": "Settings reference"}
    for page, source in manual_sources.items():
        text = source.read_text(encoding="ascii")
        heading = re.search(r"^# (.+)$", text, re.M)
        if not heading:
            print(f"error: {source.relative_to(project_root)} has no '# Title' heading")
            sys.exit(1)
        titles[page] = heading.group(1)
    toc_groups = manual_toc.load(project_root)
    for page, source in manual_sources.items():
        text = source.read_text(encoding="ascii")
        if page == "index":
            # The start page is the first row of the on-device Help list,
            # where the list itself is the table of contents. On the web
            # the same page gets the full list of pages appended.
            text = text.rstrip("\n") + "\n\n## All pages\n"
            for title, ids, _section in toc_groups:
                text += f"\n### {title}\n\n"
                text += "".join(f"- [{titles[i]}]({manual_page_link(i)})\n" for i in ids if i != "index")
        add(f"manual/{page}.md", text, str(source.relative_to(project_root)), write=False)
    for name in ("meshcore-protocol", "remote-control"):
        path = f"{name}.md"
        pages[path] = ((project_root / "docs" / path).read_text(), "docs/" + path, {})
    # These two directories are wholly generated. Remove pages whose source
    # disappeared so removed modules/guides do not survive in the publication.
    expected = written | {p.removesuffix(".md") + ".html" for p in pages}
    for directory in (docs_dir, user_docs_dir):
        for old in directory.rglob("*"):
            if old.suffix in (".md", ".html") and old.relative_to(project_root / "docs").as_posix() not in expected:
                old.unlink()
    # The HTML site needs the third-party markdown package; the Markdown
    # reference for the SD card does not, so keep that path dependency-free.
    try:
        from docs_site import build_site, web_url
    except ImportError:
        print("\nMarkdown reference written. Skipped the HTML site: "
              "install tools/requirements-docs.txt to build the HTML site.")
        return
    manual_nav = [(title, [(web_url(f"manual/{i}.md"), titles[i]) for i in ids], section)
                  for title, ids, section in toc_groups]
    build_site(project_root, pages, manual_nav)

    print(f"\n✓ Documentation generated successfully!")
    print(f"  Development docs: {docs_dir}")
    print(f"  User docs: {user_docs_dir}")

if __name__ == '__main__':
    main()
