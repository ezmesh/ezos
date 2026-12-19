"""Exercise the production body callback guard at size_t boundaries."""
from pathlib import Path
import subprocess
import tempfile
s = Path('src/lua/bindings/http_bindings.cpp').read_text()
guard = next(line.strip() for line in s.splitlines() if 'index > b->cap - len' in line)
with tempfile.TemporaryDirectory() as d:
    p = Path(d)
    (p/'test.cpp').write_text('''#include <cassert>
#include <cstddef>
#include <cstdint>
struct Buffer { size_t cap; };
bool accepts(size_t index, size_t len, Buffer* b) {
''' + guard.replace('return;', 'return false;') + '''
return true;
}
int main() {
 Buffer b{1024};
 assert(!accepts(SIZE_MAX-50, 100, &b));
 assert(!accepts(0, SIZE_MAX, &b));
 assert(!accepts(1024, 1, &b));
 assert(accepts(924, 100, &b));
 assert(accepts(1024, 0, &b));
}
''')
    subprocess.run(['c++', str(p/'test.cpp'), '-o', str(p/'test')], check=True)
    subprocess.run([str(p/'test')], check=True)
