"""Exercise the production radio queue cancellation with mixed user/relay traffic."""
from pathlib import Path
import subprocess, tempfile
s = Path('src/hardware/radio.cpp').read_text()
a = s.index('void Radio::cancelRelays() {')
b = s.index('\nRadioResult Radio::queueSend', a)
body = s[a:b].replace('void Radio::cancelRelays()', 'void cancelRelays()')
program = '''#include <deque>
#include <cassert>
struct Packet { bool relay; int id; };
std::deque<Packet> _txQueue;
''' + body + '''
int main() {
 _txQueue = {{false,1},{true,2},{true,3},{false,4},{true,5}};
 cancelRelays(); assert(_txQueue.size()==2);
 assert(_txQueue[0].id==1 && _txQueue[1].id==4);
 cancelRelays(); assert(_txQueue.size()==2);
 _txQueue.clear(); cancelRelays();
}
'''
with tempfile.TemporaryDirectory() as d:
 p = Path(d)/'test.cpp'; p.write_text(program)
 subprocess.run(['c++','-std=c++17','-Wall','-Werror',str(p),'-o',d+'/test'],check=True)
 subprocess.run([d+'/test'],check=True)
print('relay cancellation passed')
