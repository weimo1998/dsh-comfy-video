  function countColl(coll) {
    if (!coll) { return 0; }
    try { if (typeof coll.numItems === 'number') { return coll.numItems; } } catch (e) {}
    try { return coll.length; } catch (e2) {}
    return 0;
  }
  var out = { ok: true };
  try { out.appVersion = String(app.version); } catch (e) { out.appVersionError = String(e); }
  try { if (typeof app.build !== 'undefined') { out.build = String(app.build); } } catch (eBuild) {}
  var p = null;
  try { p = app.project; } catch (eP) { out.projectError = String(eP); }
  out.hasProject = !!p;
  if (p) {
    try { out.projectPath = String(p.path || ''); } catch (ePath) { out.projectPathError = String(ePath); }
    try { out.projectName = String(p.name || ''); } catch (eName) {}
    try {
      var active = p.activeSequence;
      if (active) { out.activeSequence = String(active.name); }
    } catch (eActive) {}
    try {
      var seqs = p.sequences;
      var names = [];
      var n = countColl(seqs);
      for (var i = 0; i < n; i++) {
        try { names.push(String(seqs[i].name)); } catch (eSeq) {}
      }
      out.sequences = names;
    } catch (eSeqs) {}
  }
  return __dshJson(out);
