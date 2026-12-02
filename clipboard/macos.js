// Called by the clipboard bridge with one JSON request. Only stdout carries data.
ObjC.import("AppKit");
ObjC.import("CoreServices");
ObjC.bindFunction("open", ["int", ["char *", "int"]]);
ObjC.bindFunction("read", ["long", ["int", "void *", "unsigned long"]]);

const stdout = $.NSFileHandle.fileHandleWithStandardOutput;
const files = $.NSFileManager.defaultManager;

let started = false;
class ClipboardError extends Error {}

function header(fields) {
    started = true;
    stdout.writeData($(JSON.stringify(fields) + "\n").dataUsingEncoding($.NSUTF8StringEncoding));
}

function ensureCurrent(board, generation) {
    if (Number(board.changeCount) !== generation) throw new ClipboardError("Clipboard changed");
}

function regularFileSize(path) {
    const attributes = files.attributesOfItemAtPathError(path, null);
    if (attributes.isNil() || !attributes.objectForKey($.NSFileType).isEqual($.NSFileTypeRegular))
        return null;
    return ObjC.unwrap(attributes.objectForKey($.NSFileSize));
}

function fileURL(item) {
    const value = item.stringForType("public.file-url");
    if (value.isNil()) return null;
    const url = $.NSURL.URLWithString(value);
    if (url.isNil() || !url.isFileURL) return null;
    const host = ObjC.unwrap(url.host);
    const path = ObjC.unwrap(url.path);
    if ((host && host.toLowerCase() !== "localhost") || !path ||
        !path.startsWith("/") || path.includes("\0") || regularFileSize(path) === null)
        return null;
    return url;
}

function plainTextType(types) {
    return types.includes("public.utf8-plain-text") ? "public.utf8-plain-text" :
        types.find(t => t === "NSStringPboardType" || $.UTTypeConformsTo($(t), $("public.plain-text")));
}

function describe(item) {
    const types = ObjC.deepUnwrap(item.types);
    const info = {types, mimeTypes: {}, textType: plainTextType(types)};
    if (types.includes("public.file-url")) {
        info.fileReference = true;
        const url = fileURL(item);
        if (url) info.fileName = ObjC.unwrap(url.lastPathComponent);
    }
    for (const type of types) {
        if (!$.UTTypeConformsTo($(type), $("public.data")) || $.UTTypeConformsTo($(type), $("public.url")))
            continue;
        const mime = $.UTTypeCopyPreferredTagWithClass($(type), $.kUTTagClassMIMEType);
        if (mime) info.mimeTypes[type] = ObjC.unwrap(ObjC.castRefToObject(mime));
        const tag = $.UTTypeCopyPreferredTagWithClass($(type), $.kUTTagClassFilenameExtension);
        const extension = ObjC.unwrap(ObjC.castRefToObject(tag));
        if (!info.preferredType && extension) {
            info.preferredType = type;
            info.extension = extension;
        }
        if (!info.imageType && type !== "public.image" && $.UTTypeConformsTo($(type), $("public.image"))) {
            info.imageType = type;
            if (extension) info.imageExtension = extension;
        }

    }
    return info;
}

function utf8Text(item, type) {
    if (!type) throw new ClipboardError("No plain text on clipboard item");
    let string;
    if (type === "public.utf16-plain-text" || type === "public.utf16-external-plain-text") {
        const data = item.dataForType(type);
        if (data.isNil()) throw new ClipboardError("Text is unavailable");
        const encoding = type === "public.utf16-plain-text" ?
            $.NSUTF16LittleEndianStringEncoding : $.NSUTF16StringEncoding;
        string = $.NSString.alloc.initWithDataEncoding(data, encoding);
    } else {
        string = item.stringForType(type);
    }
    if (string.isNil()) throw new ClipboardError("Invalid clipboard text");
    return string.dataUsingEncoding($.NSUTF8StringEncoding);
}

function streamFile(board, generation, item) {
    const url = fileURL(item);
    if (!url) throw new ClipboardError("No regular local file on clipboard item");
    // O_NOFOLLOW | O_NONBLOCK prevents a replaced link or FIFO from changing what we read.
    const fd = $.open(ObjC.unwrap(url.path), 0x100 | 0x004);
    if (fd < 0) throw new ClipboardError("Cannot open clipboard file");
    const handle = $.NSFileHandle.alloc.initWithFileDescriptorCloseOnDealloc(fd, true);
    try {
        const size = regularFileSize("/dev/fd/" + fd);
        if (!Number.isSafeInteger(size)) throw new ClipboardError("Invalid clipboard file");
        ensureCurrent(board, generation);
        header({ok: true, size});
        let remaining = size;
        const capacity = Math.min(size, 1024 * 1024);
        const buffer = $.NSMutableData.dataWithLength(capacity);
        while (remaining > 0) {
            const count = Number($.read(fd, buffer.mutableBytes, Math.min(capacity, remaining)));
            if (count <= 0) throw new ClipboardError("Clipboard file could not be read in full");
            stdout.writeData(count === capacity ? buffer : buffer.subdataWithRange($.NSMakeRange(0, count)));
            remaining -= count;
        }
    } finally {
        handle.closeFile;
    }
}

function handleRequest(argv) {
    const request = JSON.parse(argv[0]);
    const board = $.NSPasteboard.generalPasteboard;
    const generation = Number(board.changeCount);
    const items = board.pasteboardItems;
    if (request.op === "list") {
        const entries = [];
        for (let i = 0; i < items.count; ++i) entries.push(describe(items.objectAtIndex(i)));
        ensureCurrent(board, generation);
        header({ok: true, generation, items: entries});
        return;
    }
    ensureCurrent(board, request.generation);
    if (!Number.isInteger(request.item) || request.item < 0 || request.item >= items.count)
        throw new ClipboardError("Invalid clipboard item");
    const item = items.objectAtIndex(request.item);
    if (request.op === "file") return streamFile(board, generation, item);
    const types = ObjC.deepUnwrap(item.types);
    let data;
    switch (request.op) {
    case "read":
        if (!types.includes(request.type)) throw new ClipboardError("Unknown clipboard type");
        data = item.dataForType(request.type);
        break;
    case "text":
        data = utf8Text(item, plainTextType(types));
        break;
    default:
        throw new ClipboardError("Unknown clipboard operation");
    }
    if (data.isNil()) throw new ClipboardError("Clipboard data is unavailable");
    ensureCurrent(board, generation);
    header({ok: true, size: Number(data.length)});
    stdout.writeData(data);
}

function run(argv) {
    try {
        handleRequest(argv);
    } catch (error) {
        if (started) throw error;
        header({ok: false, error: error instanceof ClipboardError ? error.message : "Invalid clipboard request or unavailable data"});
    }
}
