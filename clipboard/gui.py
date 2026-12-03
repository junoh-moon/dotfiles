"""Serve an SSH client's clipboard on its private X11 display."""
import contextlib
import io
import mimetypes
import os
from pathlib import Path
import select
import shlex
import signal
import subprocess
import sys


TEXT_TARGETS = ('UTF8_STRING', 'text/plain;charset=utf-8', 'text/plain')
FILE_TARGETS = ('text/uri-list', 'x-special/gnome-copied-files')


def session(argv, api):
    # A separate process keeps GTK's event loop independent of the foreground app.
    if argv[0] != '--serve':
        env = dict(os.environ, GDK_BACKEND='x11', QT_QPA_PLATFORM='xcb', MOZ_ENABLE_WAYLAND='0')
        env.pop('WAYLAND_DISPLAY', None)
        with contextlib.ExitStack() as cleanup:
            def interrupted(signum, _frame):
                raise SystemExit(128 + signum)
            for sig in (signal.SIGHUP, signal.SIGTERM):
                cleanup.callback(signal.signal, sig, signal.signal(sig, interrupted))
            # Activated desktop services must not inherit the SSH command's stdout.
            rd, wr = os.pipe()
            with os.fdopen(rd, 'rb') as address:
                try:
                    bus = cleanup.enter_context(subprocess.Popen(
                        ['dbus-daemon', '--session', '--nofork', f'--print-address={wr}'],
                        pass_fds=(wr,), stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                        start_new_session=True))
                    cleanup.callback(bus.terminate)
                finally:
                    os.close(wr)
                if not select.select([address], [], [], 10)[0]:
                    raise ValueError('private desktop session bus did not start')
                env['DBUS_SESSION_BUS_ADDRESS'] = address.readline().decode().strip()
                if not env['DBUS_SESSION_BUS_ADDRESS']:
                    raise ValueError('private desktop session bus is unavailable')
            provider = cleanup.enter_context(subprocess.Popen(
                ['/usr/bin/python3', sys.argv[0], '_gui', '--serve'],
                env=env, stdout=subprocess.PIPE, start_new_session=True))
            cleanup.callback(provider.terminate)
            if not select.select([provider.stdout], [], [], 70)[0] or provider.stdout.readline() != b'ready\n':
                raise ValueError('could not initialize the forwarded GUI clipboard')
            app = cleanup.enter_context(subprocess.Popen(argv, env=env))
            cleanup.callback(app.terminate)
            # The interactive foreground process handles its own Ctrl+C.
            cleanup.callback(signal.signal, signal.SIGINT, signal.signal(signal.SIGINT, signal.SIG_IGN))
            while True:
                try:
                    return app.wait(timeout=1)
                except subprocess.TimeoutExpired:
                    if provider.poll() is not None or not Path(env[api['SOCKET_ENV']]).is_socket():
                        raise ValueError('GUI clipboard connection closed')

    import gi
    gi.require_version('Gtk', '3.0')
    gi.require_version('Gdk', '3.0')
    from gi.repository import Gtk, Gdk, GLib

    socket = os.environ[api['SOCKET_ENV']]
    owner = Gtk.Invisible()
    owner.realize()
    selection = Gdk.SELECTION_CLIPBOARD
    generation = None
    targets = {}
    items = []
    paths = []

    def refresh():
        nonlocal generation, items, paths
        with api['response'](socket, {'op': 'list'}) as (manifest, _):
            if manifest['generation'] == generation:
                return True
        generation = manifest['generation']
        items = manifest['items']
        paths = []
        targets.clear()
        refs = [i for i, item in enumerate(items) if item.get('fileReference')]
        if refs and all(items[i].get('fileName') for i in refs):
            for mime in FILE_TARGETS:
                targets[mime] = ('files', refs)
            for mime in TEXT_TARGETS:
                targets[mime] = ('paths', refs)
        for i, item in enumerate(items):
            if item.get('fileReference'):
                continue
            if item.get('textType'):
                for target in TEXT_TARGETS:
                    targets.setdefault(target, ('text', {'item': i}))
            for typ in item['types']:
                if not api['readable'](item, typ):
                    continue
                mime = item.get('mimeTypes', {}).get(typ, typ)
                if '/' not in mime and typ == item.get('imageType'):
                    mime = mimetypes.guess_type('f.' + item.get('imageExtension', ''))[0] or typ
                if '/' in mime and mime.lower() not in FILE_TARGETS:
                    targets.setdefault(mime, ('read', {'item': i, 'type': typ}))
        if items and all(item.get('imageType') for item in items):
            for target in TEXT_TARGETS:
                targets.setdefault(target, ('paths', range(len(items))))
        Gtk.selection_clear_targets(owner, selection)
        for name in targets:
            Gtk.selection_add_target(owner, selection, Gdk.Atom.intern(name, False), 0)
        if not Gtk.selection_owner_set(owner, selection, Gdk.CURRENT_TIME):
            raise ValueError('could not own private display clipboard')
        return True

    def provide(widget, data, info, timestamp):
        nonlocal paths
        name = data.get_target().name()
        try:
            if name not in targets:
                return
            op, value = targets[name]
            if op in ('files', 'paths'):
                if paths:
                    with api['response'](socket, {'op': 'list'}) as (manifest, _):
                        if manifest['generation'] != generation:
                            return
                if not paths or not all(os.path.isfile(p) for p in paths):
                    payloads = api['item_payloads'](
                        socket, generation, ((i, items[i]) for i in value), True)
                    with contextlib.closing(payloads):
                        paths = api['materialize'](None, True, payloads)
                if op == 'paths':
                    if any(not os.fsdecode(p).isprintable() for p in paths):
                        raise ValueError('file path contains terminal control characters')
                    payload = shlex.join(os.fsdecode(p) for p in paths).encode()
                else:
                    uris = [Path(os.fsdecode(p)).as_uri() for p in paths]
                    payload = ('copy\n' + '\n'.join(uris) if name.startswith('x-special/') else '\r\n'.join(uris) + '\r\n').encode()
            else:
                with api['response'](socket, dict(value, op=op, generation=generation)) as (h, stream):
                    out = io.BytesIO()
                    api['copy_payload'](h, stream, out)
                    payload = out.getvalue()
            data.set(data.get_target(), 8, payload)
        except (OSError, ValueError) as error:
            print(f'clipboard: {error}', file=sys.stderr)

    owner.connect('selection-get', provide)
    refresh()
    print('ready', flush=True)
    def tick():
        try:
            return refresh()
        except ValueError:
            # The source may change while the platform provider is enumerating it.
            return True
        except OSError:
            Gtk.main_quit()
            return False
    GLib.timeout_add(1200, tick)
    Gtk.main()
    return 0
