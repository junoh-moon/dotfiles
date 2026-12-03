"""Serve the active X11 or XWayland CLIPBOARD selection over the clipboard socket."""

from concurrent.futures import Future
import io
import json
import mimetypes
import os
import secrets
import stat
import threading
from urllib.parse import unquote_to_bytes, urlsplit


def clipboard_files(data):
    """Keep file references in selection order, including unavailable entries."""
    paths = []
    for line in data.splitlines():
        if not line.lower().startswith(b'file:'):
            continue
        path = None
        try:
            url = urlsplit(os.fsdecode(line))
            candidate = os.fsdecode(unquote_to_bytes(url.path))
            if (url.netloc.lower() in ('', 'localhost') and candidate.startswith('/') and
                    stat.S_ISREG(os.lstat(candidate).st_mode)):
                path = candidate
        except (ValueError, OSError):
            pass
        paths.append(path)
    return paths


def open_regular(path):
    """Open a regular file without following a replaced link or blocking on a FIFO."""
    source = os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb')
    info = os.fstat(source.fileno())
    if not stat.S_ISREG(info.st_mode):
        source.close()
        raise ValueError('copied file is no longer a regular file')
    return source, info.st_size


def serve_linux(path, serve):
    if not os.environ.get('DISPLAY'):
        raise ValueError('sharing a Linux clipboard requires an X11 or XWayland display')
    os.environ['GDK_BACKEND'] = 'x11'
    try:
        import gi
        gi.require_version('Gtk', '3.0')
        gi.require_version('Gdk', '3.0')
        from gi.repository import Gdk, GLib, Gtk
    except (ImportError, ValueError) as error:
        raise ValueError('sharing an X11 clipboard requires GTK 3 and system Python PyGObject') from error

    if not Gtk.init_check([])[0]:
        raise ValueError('cannot connect to the X11 clipboard display')
    display = Gdk.Display.get_default()
    if not display.supports_selection_notification():
        raise ValueError('this display cannot notify clipboard ownership changes (XFIXES required)')
    board = Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD)
    generation = secrets.randbits(48)
    entries = None
    paths = []

    def changed(*_):
        nonlocal generation, entries
        generation += 1
        entries = None

    board.connect('owner-change', changed)
    display.request_selection_notification(Gdk.SELECTION_CLIPBOARD)

    def selection(target):
        data = board.wait_for_contents(Gdk.Atom.intern(target, False))
        if data is None or data.get_length() < 0:
            raise ValueError('clipboard format is unavailable')
        return data

    def inspect():
        ok, atoms = board.wait_for_targets()
        # These ICCCM targets negotiate or modify a selection and contain no copied data.
        control = {'TARGETS', 'TIMESTAMP', 'SAVE_TARGETS', 'MULTIPLE', 'DELETE',
                   'INSERT_PROPERTY', 'INSERT_SELECTION', 'TARGET_SIZES'}
        types = [atom.name() for atom in atoms if atom.name() not in control] if ok else []
        if not types:
            return [], []
        names = {t.lower(): t for t in types}
        text = names.get('text/plain;charset=utf-8') or names.get('utf8_string')
        if not text:
            text = next((t for t in types if t.lower().startswith('text/plain;')), None)
        if not text:
            text = next((names[t] for t in ('text/plain', 'compound_text', 'text', 'string') if t in names), None)
        image = next((t for t in types if t.lower().startswith('image/')), None)
        info = {'types': types}
        if text:
            info['textType'] = text
        if image:
            info['imageType'] = image
            extension = mimetypes.guess_extension(image.partition(';')[0].lower(), strict=False)
            if extension:
                info['imageExtension'] = extension.lstrip('.')
        for target in types:
            mime = target.partition(';')[0].lower()
            if mime == 'text/uri-list':
                continue
            extension = mimetypes.guess_extension(mime, strict=False)
            if extension:
                info.update(preferredType=target, extension=extension.lstrip('.'))
                break
        uri_type = names.get('text/uri-list') or names.get('x-special/gnome-copied-files')
        files = []
        if uri_type:
            try:
                files = clipboard_files(selection(uri_type).get_data())
            except ValueError:
                pass  # Other representations may still be available.
        items = [info] + [{'types': []} for _ in files[1:]]
        for item, filename in zip(items, files):
            item['fileReference'] = True
            if filename is not None:
                item['fileName'] = os.path.basename(filename)
        return items, files

    def fetch(request):
        nonlocal entries, paths
        before = generation
        op = request['op']
        if op != 'list' and (type(request.get('generation')) is not int or request['generation'] != before):
            raise ValueError('clipboard changed')
        if entries is None:
            items, files = inspect()
            if before != generation:
                raise ValueError('clipboard changed')
            entries, paths = items, files
        if op == 'list':
            return {'ok': True, 'generation': before, 'items': entries}, None
        i = request.get('item')
        if type(i) is not int or not 0 <= i < len(entries):
            raise ValueError('invalid clipboard item')
        info = entries[i]
        if op == 'file':
            if i >= len(paths) or paths[i] is None:
                raise ValueError('no regular local file on clipboard item')
            source, size = open_regular(paths[i])
            return {'ok': True, 'size': size}, source
        if op == 'read':
            target = request.get('type')
            if target not in info['types']:
                raise ValueError('unknown clipboard format')
            raw = selection(target).get_data()
        elif op == 'text' and 'textType' in info:
            target = info['textType']
            data = selection(target)
            if target == 'STRING':
                raw = data.get_data().decode('latin-1').encode()
            elif target in ('TEXT', 'COMPOUND_TEXT'):
                text = data.get_text()
                if text is None:
                    raise ValueError('could not decode clipboard text')
                raw = text.encode()
            else:
                _, _, charset = target.lower().partition('charset=')
                raw = data.get_data().decode(charset.strip('"') or 'utf-8').encode()
        else:
            raise ValueError('clipboard item does not offer the requested format')
        if before != generation:
            raise ValueError('clipboard changed')
        return {'ok': True, 'size': len(raw)}, io.BytesIO(raw)

    # GTK waits run nested GLib loops. Serialize selection requests on the GUI thread.
    lock = threading.Lock()

    def respond(request, output):
        result = Future()

        def in_gtk():
            try:
                result.set_result(fetch(request))
            except Exception as error:
                result.set_exception(error)
            return False

        try:
            with lock:
                GLib.idle_add(in_gtk)
                header, body = result.result()
        except Exception as error:
            header, body = {'ok': False, 'error': str(error)}, None
        try:
            output.write((json.dumps(header) + '\n').encode())
            remaining = header['size'] if body is not None else 0
            while remaining:
                chunk = body.read(min(remaining, 1024 * 1024))
                if not chunk:
                    break
                output.write(chunk)
                remaining -= len(chunk)
        finally:
            if body is not None:
                body.close()

    loop = GLib.MainLoop()
    listener = Future()

    def listen():
        try:
            serve(path, respond)
            listener.set_result(None)
        except Exception as error:
            listener.set_exception(error)
        finally:
            GLib.idle_add(loop.quit)

    threading.Thread(target=listen, daemon=True).start()
    loop.run()
    listener.result()
