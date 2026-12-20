"""Compile the actual node insertion block without ESP32 dependencies."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
source = (root / 'src/mesh/meshcore.cpp').read_text()
block = source[source.index('    if (_nodes.size() >= kInMemoryCap)'):source.index('    markDirty();', source.index('    if (_nodes.size() >= kInMemoryCap)'))]
program = '''
#include <vector>
#include <algorithm>
#include <cassert>
#include <cstddef>
#include <cstdint>
uint32_t millis() { return 1000; }
struct NodeInfo { unsigned lastSeen; bool hasPublicKey; unsigned key; };
constexpr size_t kInMemoryCap = 128;
int main() {
 std::vector<NodeInfo> _nodes;
 for (unsigned i=0; i<200; ++i) {
  NodeInfo node{i, i<128, i<128 ? i : 0};
''' + block + '''
  assert(_nodes.size() == std::min(size_t(i+1), kInMemoryCap));
 }
 for (auto n : _nodes) {
  assert(n.lastSeen >= 72);
  if(n.lastSeen >= 128) assert(!n.hasPublicKey && n.key == 0);
 }
}
'''
with tempfile.TemporaryDirectory() as d:
    cpp = Path(d) / 'test.cpp'
    cpp.write_text(program)
    subprocess.run(['c++', '-std=c++17', str(cpp), '-o', d+'/test'], check=True)
    subprocess.run([d+'/test'], check=True)
print('mesh node limit: PASS')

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
