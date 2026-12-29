"""Compile the rebroadcast admission guards from meshcore.cpp without ESP32 dependencies."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
source = (root / 'src/mesh/meshcore.cpp').read_text()
# The in-memory node cap lives in src/mesh/node_table.h and is covered by
# tools/tests/identity/test_node_table.cpp.

# Exercise the exact admission guard from each production scheduling path.
for name in ('scheduleRebroadcast', 'scheduleRawRebroadcast', 'forwardDirect'):
    start = source.index('void MeshCore::' + name + '(')
    guard_start = source.index('    if (_pendingRebroadcasts.size()', start)
    guard = source[guard_start:source.index('\n', guard_start)]
    program = '''
#include <vector>
#include <cassert>
#include <cstddef>
constexpr size_t kMaxPendingRebroadcasts = 32;
std::vector<int> _pendingRebroadcasts;
void enqueue(int value) {
''' + guard + '''
 _pendingRebroadcasts.push_back(value);
}
int main() {
 for(int i=0;i<100;++i) enqueue(i);
 assert(_pendingRebroadcasts.size()==32);
 for(int i=0;i<32;++i) assert(_pendingRebroadcasts[i]==i);
 _pendingRebroadcasts.erase(_pendingRebroadcasts.begin());
 enqueue(101);
 assert(_pendingRebroadcasts.size()==32);
 assert(_pendingRebroadcasts.back()==101);
}
'''
    with tempfile.TemporaryDirectory() as d:
        cpp = Path(d) / 'test.cpp'
        cpp.write_text(program)
        subprocess.run(['c++', '-std=c++17', str(cpp), '-o', d+'/test'], check=True)
        subprocess.run([d+'/test'], check=True)
    print(name + ' limit: PASS')
