/*
 * DSH Premiere Bridge - hidden CEP panel that polls a file queue and runs
 * ExtendScript inside Adobe Premiere Pro through __adobe_cep__.evalScript.
 *
 * Installed copy lives in:
 *   %APPDATA%\Adobe\CEP\extensions\com.local.dsh.videoprod.premiere
 * Runtime queue lives in the stateDir named by config.json (written by pr.ps1).
 */
(function () {
  'use strict';

  // CEP's getSystemPath('extension') returns a file:// URL (not a plain Windows path).
  function fileUrlToPath(p) {
    var s = String(p || '');
    if (/^file:/i.test(s)) {
      s = s.replace(/^file:\/{2,3}/i, '');
      try { s = decodeURIComponent(s); } catch (eDec) { }
      s = s.replace(/\//g, '\\');
    }
    return s;
  }

  function cepDiag(name, text) {
    try {
      var d = '';
      try { d = fileUrlToPath(window.__adobe_cep__.getSystemPath('extension')); } catch (e0) { }
      if (d && window.cep && window.cep.fs && window.cep.fs.writeFile) {
        window.cep.fs.writeFile(String(d).replace(/\\/g, '/') + '/' + name, String(text));
      }
    } catch (e1) { /* ignore */ }
  }

  function extensionDir() {
    try {
      var p = window.__adobe_cep__.getSystemPath('extension');
      if (p) { return fileUrlToPath(p); }
    } catch (e) { /* ignore */ }
    try { return __dirname; } catch (e2) { return '.'; }
  }

  // CEP 12 normally exposes global require in mixed-context mode; fall back to cep_node for safety.
  var nodeRequire = null;
  var proc = null;
  try { if (typeof require === 'function') { nodeRequire = require; } } catch (eReq0) { }
  try { if (typeof process !== 'undefined' && process) { proc = process; } } catch (eProc0) { }
  try {
    var cn = null;
    try { if (typeof cep_node !== 'undefined' && cep_node) { cn = cep_node; } } catch (eCn0) { }
    try { if (!cn && window.cep_node) { cn = window.cep_node; } } catch (eCn1) { }
    if (cn) {
      if (!nodeRequire && typeof cn.require === 'function') { nodeRequire = cn.require; }
      if (!proc && cn.process) { proc = cn.process; }
    }
  } catch (eCnAll) { }
  if (!proc) { proc = { pid: 0, version: 'unknown' }; }

  var fs, path, timers;
  try {
    if (!nodeRequire) { throw new Error('no require function found (global require and cep_node.require are both unavailable)'); }
    fs = nodeRequire('fs');
    path = nodeRequire('path');
    timers = nodeRequire('timers');
  } catch (e) {
    cepDiag('bridge-error.txt', 'Node require() failed: ' + String(e) + ' | stack=' + (e && e.stack ? e.stack : '') + ' | typeofRequire=' + (typeof require) + ' | hasCepNode=' + (typeof cep_node) + ' | extDir=' + extensionDir());
    setStatus('Node require() failed: ' + String(e), false);
    return;
  }

  var extDir = extensionDir();
  var cfg = null;
  try {
    cfg = JSON.parse(fs.readFileSync(path.join(extDir, 'config.json'), 'utf8'));
  } catch (e) {
    cepDiag('bridge-error.txt', 'config.json unreadable in ' + extDir + ': ' + String(e) + ' | stack=' + (e && e.stack ? e.stack : '') + ' | fs=' + (typeof fs) + ' | path=' + (typeof path));
    setStatus('config.json missing/unreadable in ' + extDir + ': ' + String(e), false);
    return;
  }

  var stateDir = cfg.stateDir;
  var logDir = cfg.logDir || path.join(stateDir, 'logs');
  var inbox = path.join(stateDir, 'inbox');
  var outbox = path.join(stateDir, 'outbox');
  var archive = path.join(stateDir, 'archive');
  var heartbeatPath = path.join(stateDir, 'heartbeat.json');
  var bootPath = path.join(stateDir, 'boot.json');
  var logPath = path.join(logDir, 'bridge.log');
  var BRIDGE_VERSION = '1.0.0';

  [stateDir, logDir, inbox, outbox, archive].forEach(function (d) {
    try { fs.mkdirSync(d, { recursive: true }); } catch (e) { /* ignore */ }
  });

  function ensureDir(d) {
    try { fs.mkdirSync(d, { recursive: true }); } catch (e) { /* ignore */ }
  }

  function nowIso() { return new Date().toISOString(); }

  var lastLogMessage = '';
  function log(msg, quietRepeat) {
    try {
      if (quietRepeat && msg === lastLogMessage) { return; }
      lastLogMessage = msg;
      try {
        var st = fs.statSync(logPath);
        if (st.size > 2 * 1024 * 1024) {
          try { fs.unlinkSync(logPath + '.1'); } catch (e0) { /* ignore */ }
          fs.renameSync(logPath, logPath + '.1');
        }
      } catch (e1) { /* no log yet */ }
      fs.appendFileSync(logPath, '[' + nowIso() + '] ' + msg + '\r\n', 'utf8');
    } catch (e2) { /* ignore */ }
  }

  function writeAtomic(file, text) {
    var tmp = file + '.tmp-' + proc.pid + '-' + Date.now();
    fs.writeFileSync(tmp, text, 'utf8');
    fs.renameSync(tmp, file);
  }

  function setStatus(text, ok) {
    try {
      var s = document.getElementById('status');
      var d = document.getElementById('detail');
      if (s) { s.textContent = ok ? 'DSH Premiere Bridge: running' : 'DSH Premiere Bridge: error'; s.className = ok ? 'ok' : 'bad'; }
      if (d) { d.textContent = text; }
    } catch (e) { /* ignore */ }
  }

  var busy = false;
  var currentId = null;
  var startedAt = Date.now();
  var lastCommandLabel = '';

  function heartbeat() {
    var hb = {
      bridgeVersion: BRIDGE_VERSION,
      pid: proc.pid,
      startedAt: startedAt,
      startedAtIso: new Date(startedAt).toISOString(),
      epochMs: Date.now(),
      iso: nowIso(),
      busy: busy,
      currentId: currentId,
      lastCommandLabel: lastCommandLabel
    };
    try { writeAtomic(heartbeatPath, JSON.stringify(hb)); } catch (e) { /* ignore */ }
  }

  function resultFile(id) { return path.join(outbox, 'res-' + id + '.json'); }

  function writeResult(id, ok, resultText, errorText, startedEpoch, label) {
    var payload = {
      id: id,
      ok: ok,
      result: resultText,
      error: errorText || '',
      label: label || '',
      startedAt: startedEpoch,
      finishedAt: Date.now(),
      elapsedMs: Date.now() - startedEpoch
    };
    try {
      writeAtomic(resultFile(id), JSON.stringify(payload));
      log('result id=' + id + ' ok=' + ok + ' elapsedMs=' + payload.elapsedMs + ' label=' + label, false);
    } catch (e) {
      log('failed to write result id=' + id + ': ' + String(e), false);
    }
  }

  function moveToArchive(file) {
    try {
      var name = path.basename(file);
      fs.renameSync(file, path.join(archive, name + '.' + Date.now()));
    } catch (e) {
      try { fs.unlinkSync(file); } catch (e2) { /* ignore */ }
    }
  }

  // Move stale commands left over from a previous session to failed results.
  function recoverStaleCommands() {
    try {
      var files = fs.readdirSync(inbox);
      files.forEach(function (f) {
        if (!/^cmd-.*\.json$/.test(f)) { return; }
        var p = path.join(inbox, f);
        var id = f.replace(/^cmd-/, '').replace(/\.json$/, '');
        try {
          var cmd = JSON.parse(fs.readFileSync(p, 'utf8'));
          if (cmd && cmd.id) { id = cmd.id; }
        } catch (e) { /* ignore */ }
        writeResult(id, false, null, 'bridge restarted before this command completed', Date.now(), 'stale');
        moveToArchive(p);
      });
    } catch (e) { /* inbox missing */ }
  }

  function handleCommandFile(file) {
    var full = path.join(inbox, file);
    var cmd;
    try {
      cmd = JSON.parse(fs.readFileSync(full, 'utf8'));
    } catch (e) {
      log('unreadable command ' + file + ': ' + String(e), false);
      moveToArchive(full);
      return;
    }
    if (!cmd || typeof cmd.script !== 'string' || !cmd.id) {
      log('invalid command ' + file, false);
      moveToArchive(full);
      return;
    }
    var id = String(cmd.id);
    var label = String(cmd.label || '');
    var t0 = Date.now();
    busy = true;
    currentId = id;
    lastCommandLabel = label;
    log('execute id=' + id + ' label=' + label + ' scriptChars=' + cmd.script.length, false);
    setStatus('running ' + label, true);
    // Remove from inbox only after reading it, so a crash leaves evidence in archive.
    moveToArchive(full);
    try {
      window.__adobe_cep__.evalScript(cmd.script, function (result) {
        var ok = true;
        var errText = '';
        var text = null;
        if (typeof result === 'undefined' || result === null) {
          text = '';
        } else {
          text = String(result);
        }
        if (text === 'EvalScript error.' || text.indexOf('EvalScript error') === 0) {
          ok = false;
          errText = 'EvalScript error (script could not be evaluated)';
        }
        writeResult(id, ok, ok ? text : null, errText, t0, label);
        busy = false;
        currentId = null;
        setStatus('idle; last: ' + label + ' (' + (Date.now() - t0) + ' ms)', true);
      });
    } catch (e) {
      writeResult(id, false, null, 'bridge evalScript call failed: ' + String(e), t0, label);
      busy = false;
      currentId = null;
      log('evalScript call failed: ' + String(e), false);
    }
  }

  function tick() {
    heartbeat();
    if (busy) { return; }
    var files;
    try {
      files = fs.readdirSync(inbox).filter(function (f) { return /^cmd-.*\.json$/.test(f); });
    } catch (e) {
      ensureDir(inbox);
      return;
    }
    if (!files.length) { return; }
    files.sort();
    handleCommandFile(files[0]);
  }

  // Boot marker
  var boot = {
    bridgeVersion: BRIDGE_VERSION,
    bootIso: nowIso(),
    bootEpochMs: Date.now(),
    pid: proc.pid,
    extensionDir: extDir,
    stateDir: stateDir,
    cepVersion: (window.__adobe_cep__ && window.__adobe_cep__.getCurrentApiVersion) ? String(window.__adobe_cep__.getCurrentApiVersion()) : 'unknown'
  };
  try { writeAtomic(bootPath, JSON.stringify(boot)); } catch (e) { /* ignore */ }
  log('bridge boot version=' + BRIDGE_VERSION + ' pid=' + proc.pid + ' extDir=' + extDir, false);
  cepDiag('bridge-boot.txt', 'boot=' + nowIso() + ' version=' + BRIDGE_VERSION + ' extDir=' + extDir + ' stateDir=' + stateDir + ' logDir=' + logDir + ' node=' + proc.version);
  recoverStaleCommands();
  heartbeat();
  setStatus('queue ready: ' + inbox, true);

  // Prefer Node's timers so Chromium background throttling cannot slow the queue.
  try {
    timers.setInterval(tick, 120);
  } catch (e) {
    setInterval(tick, 120);
  }
})();
