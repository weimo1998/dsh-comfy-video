// adobe_json.jsx -- JSON parse/stringify helper for Adobe ExtendScript (ES3).
// The same file is shipped in both ae/ and ps/ so each adapter folder is
// self-contained. ASCII only on purpose: ExtendScript decodes files using the
// system code page unless a BOM is present.
//
// Usage inside a JSX script started through ae.ps1 / ps.ps1 run_script:
//   var lib = $.global.AE_GEN_LIB || $.global.PS_GEN_LIB;   // injected by the runner
//   var args = $.global.AE_GEN_ARGS || $.global.PS_GEN_ARGS; // already parsed object
//   var text = $.global.AE_GEN_ARGS_RAW;                    // raw JSON string
//
// Usage inside a standalone script (opened in AE/PS by hand):
//   var lib = $.evalFile(new File($.getenv("ADOBE_GEN_LIB_FILE")));
//   var args = lib.readArgs("AE_GEN_ARGS", "AE_GEN_ARGS");
(function () {
    function quote(s) {
        var out = '"';
        s = String(s);
        for (var i = 0; i < s.length; i++) {
            var ch = s.charAt(i);
            var c = s.charCodeAt(i);
            if (ch === '"') { out += '\\"'; }
            else if (ch === '\\') { out += '\\\\'; }
            else if (ch === '\b') { out += '\\b'; }
            else if (ch === '\f') { out += '\\f'; }
            else if (ch === '\n') { out += '\\n'; }
            else if (ch === '\r') { out += '\\r'; }
            else if (ch === '\t') { out += '\\t'; }
            else if (c < 32) { out += '\\u' + ('0000' + c.toString(16)).slice(-4); }
            else { out += ch; }
        }
        return out + '"';
    }

    function stringify(value) {
        var stack = [];
        function walk(v, depth) {
            if (v === null || v === undefined) { return 'null'; }
            var t = typeof v;
            if (t === 'string') { return quote(v); }
            if (t === 'number') { return isFinite(v) ? String(v) : 'null'; }
            if (t === 'boolean') { return v ? 'true' : 'false'; }
            if (t === 'function') { return 'null'; }
            if (depth > 32) { return 'null'; }
            for (var k = 0; k < stack.length; k++) {
                if (stack[k] === v) { return 'null'; }
            }
            stack.push(v);
            var out;
            if (v instanceof Array) {
                var parts = [];
                for (var i = 0; i < v.length; i++) { parts.push(walk(v[i], depth + 1)); }
                out = '[' + parts.join(',') + ']';
            } else {
                var props = [];
                for (var key in v) {
                    try {
                        if (v.hasOwnProperty && !v.hasOwnProperty(key)) { continue; }
                        var pv = v[key];
                        if (typeof pv === 'function') { continue; }
                        props.push(quote(String(key)) + ':' + walk(pv, depth + 1));
                    } catch (ignore) {}
                }
                out = '{' + props.join(',') + '}';
            }
            stack.pop();
            return out;
        }
        return walk(value, 0);
    }

    function parse(text) {
        if (typeof text !== 'string') { text = String(text); }
        var at = 0;
        var len = text.length;

        function fail(msg) { throw new Error('JSON parse error at char ' + at + ': ' + msg); }
        function cur() { return text.charAt(at); }
        function skipWs() {
            while (at < len) {
                var c = text.charAt(at);
                if (c === ' ' || c === '\t' || c === '\n' || c === '\r') { at++; }
                else { break; }
            }
        }
        function parseValue() {
            skipWs();
            if (at >= len) { fail('unexpected end of input'); }
            var c = cur();
            if (c === '{') { return parseObject(); }
            if (c === '[') { return parseArray(); }
            if (c === '"') { return parseString(); }
            if (c === '-' || (c >= '0' && c <= '9')) { return parseNumber(); }
            if (text.substr(at, 4) === 'true') { at += 4; return true; }
            if (text.substr(at, 5) === 'false') { at += 5; return false; }
            if (text.substr(at, 4) === 'null') { at += 4; return null; }
            fail("unexpected character '" + c + "'");
        }
        function parseObject() {
            var obj = {};
            at++;
            skipWs();
            if (cur() === '}') { at++; return obj; }
            while (true) {
                skipWs();
                if (cur() !== '"') { fail('expected string key'); }
                var key = parseString();
                skipWs();
                if (cur() !== ':') { fail("expected ':'"); }
                at++;
                obj[key] = parseValue();
                skipWs();
                var c = cur();
                if (c === ',') { at++; continue; }
                if (c === '}') { at++; return obj; }
                fail("expected ',' or '}'");
            }
        }
        function parseArray() {
            var arr = [];
            at++;
            skipWs();
            if (cur() === ']') { at++; return arr; }
            while (true) {
                arr.push(parseValue());
                skipWs();
                var c = cur();
                if (c === ',') { at++; continue; }
                if (c === ']') { at++; return arr; }
                fail("expected ',' or ']'");
            }
        }
        function parseString() {
            var out = '';
            at++;
            while (true) {
                if (at >= len) { fail('unterminated string'); }
                var c = text.charAt(at++);
                if (c === '"') { break; }
                if (c === '\\') {
                    if (at >= len) { fail('bad escape'); }
                    var e = text.charAt(at++);
                    if (e === '"') { out += '"'; }
                    else if (e === '\\') { out += '\\'; }
                    else if (e === '/') { out += '/'; }
                    else if (e === 'b') { out += '\b'; }
                    else if (e === 'f') { out += '\f'; }
                    else if (e === 'n') { out += '\n'; }
                    else if (e === 'r') { out += '\r'; }
                    else if (e === 't') { out += '\t'; }
                    else if (e === 'u') {
                        var hex = text.substr(at, 4);
                        if (!/^[0-9a-fA-F]{4}$/.test(hex)) { fail('bad unicode escape'); }
                        out += String.fromCharCode(parseInt(hex, 16));
                        at += 4;
                    }
                    else { fail("bad escape '\\" + e + "'"); }
                } else {
                    out += c;
                }
            }
            return out;
        }
        function parseNumber() {
            var start = at;
            if (cur() === '-') { at++; }
            while (at < len && cur() >= '0' && cur() <= '9') { at++; }
            if (cur() === '.') {
                at++;
                while (at < len && cur() >= '0' && cur() <= '9') { at++; }
            }
            if (cur() === 'e' || cur() === 'E') {
                at++;
                if (cur() === '+' || cur() === '-') { at++; }
                while (at < len && cur() >= '0' && cur() <= '9') { at++; }
            }
            var s = text.substring(start, at);
            var n = Number(s);
            if (isNaN(n)) { fail("bad number '" + s + "'"); }
            return n;
        }

        var value = parseValue();
        skipWs();
        if (at < len) { fail('unexpected trailing content'); }
        return value;
    }

    function readRaw(envName) {
        var raw = null;
        try { if (envName) { raw = $.getenv(envName); } } catch (e1) {}
        if (raw === null || raw === undefined || raw === '') {
            try { raw = $.getenv('ADOBE_GEN_ARGS'); } catch (e2) {}
        }
        if (raw === null || raw === undefined) { raw = ''; }
        if (raw === '') {
            try {
                var p = $.getenv('ADOBE_GEN_ARGS_FILE');
                if (p) {
                    var f = new File(p);
                    if (f.exists) {
                        f.encoding = 'UTF-8';
                        if (f.open('r')) { raw = f.read(); f.close(); }
                    }
                }
            } catch (e3) {}
        }
        raw = String(raw).replace(/^\uFEFF/, '');
        return raw;
    }

    function readArgs(globalName, envName) {
        try {
            if (globalName && $.global && typeof $.global[globalName] !== 'undefined' && $.global[globalName] !== null) {
                return $.global[globalName];
            }
        } catch (e0) {}
        var raw = readRaw(envName || 'ADOBE_GEN_ARGS');
        if (raw === '') { return {}; }
        return parse(raw);
    }

    return {
        version: '1.0.0',
        parse: parse,
        stringify: stringify,
        quote: quote,
        readRaw: readRaw,
        readArgs: readArgs
    };
})();
