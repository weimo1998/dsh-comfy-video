/*
 * Early diagnostics for the CEP page. Uses CEP's built-in cep.fs (no Node needed)
 * and records what the browser context exposes. Results are also stored on window
 * so the DevTools protocol can read them when a .debug port is enabled.
 */
(function () {
  var info = [];
  var extDir = '';
  var rawExtDir = '';
  var writeResults = [];
  try {
    rawExtDir = String(window.__adobe_cep__.getSystemPath('extension'));
    extDir = rawExtDir;
    if (/^file:/i.test(extDir)) {
      extDir = extDir.replace(/^file:\/{2,3}/i, '');
      try { extDir = decodeURIComponent(extDir); } catch (eDec) { }
      extDir = extDir.replace(/\//g, '\\');
    }
  } catch (e0) { info.push('getSystemPath error=' + String(e0)); }
  function attempt(path, text) {
    try {
      if (window.cep && window.cep.fs && window.cep.fs.writeFile) {
        var r = window.cep.fs.writeFile(path, String(text));
        writeResults.push(path + ' => ' + (r && typeof r === 'object' ? JSON.stringify(r) : String(r)));
        return true;
      }
      writeResults.push(path + ' => cep.fs.writeFile unavailable');
      return false;
    } catch (e) {
      writeResults.push(path + ' => EXC ' + String(e));
      return false;
    }
  }
  function writeDiag(name, text) {
    if (!extDir) { return false; }
    var fwd = extDir.replace(/\\/g, '/');
    return attempt(fwd + '/' + name, text) || attempt(extDir + '\\' + name, text) || attempt(name, text);
  }
  window.__dshDiagWrite = writeDiag;

  info.push('time=' + new Date().toISOString());
  info.push('href=' + location.href);
  info.push('title=' + document.title);
  info.push('typeof require=' + (typeof require));
  info.push('typeof process=' + (typeof process));
  info.push('typeof module=' + (typeof module));
  info.push('typeof exports=' + (typeof exports));
  info.push('typeof __dirname=' + (typeof __dirname));
  info.push('typeof __filename=' + (typeof __filename));
  info.push('typeof window.cep=' + (typeof window.cep));
  info.push('typeof window.cep.fs=' + (typeof (window.cep && window.cep.fs)));
  info.push('typeof window.cep_node=' + (typeof window.cep_node));
  info.push('typeof cep_node=' + (typeof cep_node));
  info.push('typeof __adobe_cep__=' + (typeof window.__adobe_cep__));
  info.push('extensionPathRaw=' + rawExtDir);
  info.push('extensionPath=' + extDir);
  info.push('userAgent=' + navigator.userAgent);
  info.push('readyState=' + document.readyState);
  try { info.push('cepVersion=' + window.__adobe_cep__.getCurrentApiVersion()); } catch (e3) { info.push('cepVersionError=' + String(e3)); }
  try { info.push('hostEnvironment=' + JSON.stringify(window.__adobe_cep__.getHostEnvironment())); } catch (e4) { info.push('hostEnvironmentError=' + String(e4)); }

  var wrote = writeDiag('bridge-diag.txt', info.join('\r\n') + '\r\n');

  window.onerror = function (msg, src, line, col, err) {
    var stack = (err && err.stack) ? err.stack : '';
    writeDiag('bridge-error.txt', 'window.onerror: ' + msg + ' | ' + src + ':' + line + ':' + col + ' | ' + stack);
    try { var d = document.getElementById('detail'); if (d) { d.textContent = 'ERROR: ' + msg + ' (' + src + ':' + line + ')'; } } catch (e2) { }
    return false;
  };
  window.addEventListener('unhandledrejection', function (ev) {
    writeDiag('bridge-error.txt', 'unhandledrejection: ' + String(ev && ev.reason) + ' | stack=' + (ev && ev.reason && ev.reason.stack ? ev.reason.stack : ''));
  });

  window.__dshDiagState = {
    wroteDiag: wrote,
    writeResults: writeResults,
    info: info,
    extDir: extDir
  };
})();
