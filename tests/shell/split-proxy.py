# Stand-in for a socket that delivers in small pieces: listens on DST,
# forwards to the Emacs server socket SRC, and hands the server's replies to
# the client CHUNK bytes at a time.  Used by emacs-agent-split-reply.sh.
#   python3 -I split-proxy.py SRC DST CHUNK
import os
import socket
import sys
import threading
import time

src, dst, chunk = sys.argv[1], sys.argv[2], int(sys.argv[3])
if os.path.exists(dst):
    os.unlink(dst)
listener = socket.socket(socket.AF_UNIX)
# DST appears only once it accepts connections, so a caller that waits for the
# socket file never connects too early.
listener.bind(dst + ".new")
listener.listen(5)
os.rename(dst + ".new", dst)


def up(a, b):
    try:
        while data := a.recv(65536):
            b.sendall(data)
    except OSError:
        pass
    a.close()
    b.close()


def down(a, b):
    try:
        while data := a.recv(65536):
            for i in range(0, len(data), chunk):
                b.sendall(data[i:i + chunk])
                time.sleep(0.002)
    except OSError:
        pass
    a.close()
    b.close()


while True:
    client, _ = listener.accept()
    server = socket.socket(socket.AF_UNIX)
    server.connect(src)
    threading.Thread(target=up, args=(client, server), daemon=True).start()
    threading.Thread(target=down, args=(server, client), daemon=True).start()
