  var args = __DSH_ARGS__;
  var out = { ok: true, steps: [] };

  function countColl(coll) {
    if (!coll) { return 0; }
    try { if (typeof coll.numItems === 'number') { return coll.numItems; } } catch (e) {}
    try { return coll.length; } catch (e2) {}
    return 0;
  }
  function normPath(p) {
    return String(p || '').replace(/\//g, '\\').toLowerCase();
  }
  function safe(fn, fallback) {
    try { return fn(); } catch (e) { return fallback; }
  }

  if (!args.projectPath) { throw new Error('MISSING_ARG: projectPath'); }
  if (!args.outputPath) { throw new Error('MISSING_ARG: outputPath'); }
  if (!args.exportPresetPath) { throw new Error('MISSING_ARG: exportPresetPath'); }
  if (!(new File(args.projectPath)).exists) { throw new Error('PROJECT_NOT_FOUND: ' + args.projectPath); }
  if (!(new File(args.exportPresetPath)).exists) { throw new Error('EXPORT_PRESET_NOT_FOUND: ' + args.exportPresetPath); }
  if ((new File(args.outputPath)).exists) { throw new Error('OUTPUT_EXISTS: ' + args.outputPath); }

  var target = normPath(args.projectPath);
  var activePath = '';
  var hasProject = false;
  try {
    if (app.project) {
      hasProject = true;
      activePath = String(app.project.path || '');
    }
  } catch (eActive) { hasProject = false; }

  if (hasProject && activePath && normPath(activePath) !== target) {
    if (args.allowCloseOther !== true) {
      throw new Error('ANOTHER_PROJECT_OPEN: ' + activePath + ' ; close it first (render never saves or closes another project by default).');
    }
    // Explicit opt-in only: close the other project WITHOUT saving it.
    var closed = false;
    var closeError = '';
    try {
      if (typeof app.project.closeDocument === 'function') {
        try {
          app.project.closeDocument(0, 0);
          closed = true;
        } catch (eClose1) {
          try { app.project.closeDocument(); closed = true; } catch (eClose2) { closeError = String(eClose2); }
        }
      } else if (typeof app.project.close === 'function') {
        try { app.project.close(false); closed = true; } catch (eClose3) { closeError = String(eClose3); }
      } else {
        closeError = 'no closeDocument/close method';
      }
    } catch (eCloseAll) { closeError = String(eCloseAll); }
    if (!closed) { throw new Error('CLOSE_OTHER_FAILED: ' + closeError); }
    out.steps.push('closedOtherProject');
    activePath = '';
    hasProject = false;
  }

  if (!hasProject || !activePath || normPath(activePath) !== target) {
    var openError = '';
    try { app.openDocument(args.projectPath, true, true); } catch (eOpen) { openError = String(eOpen); }
    var checkPath = '';
    try { checkPath = String(app.project.path || ''); } catch (eCheck) {}
    if (normPath(checkPath) !== target) {
      throw new Error('OPEN_PROJECT_FAILED: ' + (openError || ('active=' + checkPath)));
    }
    out.steps.push('openProject');
  } else {
    out.steps.push('projectAlreadyOpen');
  }

  var project = app.project;
  if (!project) { throw new Error('OPEN_PROJECT_FAILED: app.project is null'); }
  out.projectPath = String(project.path || '');

  // Enumerate sequences.
  var names = [];
  var seq = null;
  var wanted = String(args.sequenceName || '');
  try {
    var seqs = project.sequences;
    var n = countColl(seqs);
    for (var i = 0; i < n; i++) {
      var s = seqs[i];
      var sname = String(s.name || '');
      names.push(sname);
      if (wanted !== '' && sname === wanted && !seq) { seq = s; }
    }
  } catch (eSeqs) {}

  if (wanted === '' ) {
    try { if (project.activeSequence) { seq = project.activeSequence; } } catch (eAct) {}
    if (!seq && names.length) {
      try { seq = project.sequences[0]; } catch (eFirst) {}
    }
  }
  if (!seq) {
    throw new Error('SEQUENCE_NOT_FOUND: ' + wanted + ' ; available=' + names.join(' | '));
  }
  out.sequence = {
    name: safe(function () { return String(seq.name || ''); }, ''),
    id: safe(function () { return String(seq.sequenceID || ''); }, ''),
    width: safe(function () { return seq.frameSizeHorizontal; }, null),
    height: safe(function () { return seq.frameSizeVertical; }, null),
    timebaseTicksPerFrame: safe(function () { return String(seq.timebase); }, ''),
    endSeconds: safe(function () { return seq.end.seconds; }, null),
    videoTrackCount: safe(function () { return countColl(seq.videoTracks); }, null)
  };

  try { project.openSequence(seq.sequenceID); } catch (eOpenSeq) { out.openSequenceWarning = String(eOpenSeq); }
  try { if (project.activeSequence) { seq = project.activeSequence; } } catch (eActiveSeq) {}

  // Export. Premiere does not save the project here.
  var exportReturn = null;
  var exportThrow = '';
  try { exportReturn = seq.exportAsMediaDirect(args.outputPath, args.exportPresetPath, 0); } catch (eExport) { exportThrow = String(eExport); }
  if (exportThrow) { throw new Error('EXPORT_FAILED: ' + exportThrow + ' | exportReturn=' + exportReturn); }
  out.exportReturn = exportReturn === null || typeof exportReturn === 'undefined' ? null : String(exportReturn);
  var exportedFile = new File(args.outputPath);
  if (!exportedFile.exists || exportedFile.length <= 0) {
    throw new Error('EXPORT_FAILED: output missing or empty; exportReturn=' + exportReturn);
  }
  out.outputPath = args.outputPath;
  out.outputBytes = exportedFile.length;
  out.steps.push('export');
  out.exported = true;
  return __dshJson(out);
