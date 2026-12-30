  var args = __DSH_ARGS__;
  var out = { ok: true, steps: [], clips: [] };
  var TICKS_PER_SECOND = 254016000000;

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
  function walkFind(root, target, depth) {
    if (!root || depth > 6) { return null; }
    var kids = null;
    try { kids = root.children; } catch (e) { kids = null; }
    if (!kids) { return null; }
    var n = countColl(kids);
    for (var i = 0; i < n; i++) {
      var item = kids[i];
      var mp = '';
      try { mp = String(item.getMediaPath() || ''); } catch (e2) { mp = ''; }
      if (mp && normPath(mp) === target) { return item; }
      if (!mp) {
        var found = walkFind(item, target, depth + 1);
        if (found) { return found; }
      }
    }
    return null;
  }
  function collectVideoClips(seq) {
    var arr = [];
    try {
      var tracks = seq.videoTracks;
      var tn = countColl(tracks);
      for (var t = 0; t < tn; t++) {
        var clips = tracks[t].clips;
        var cn = countColl(clips);
        for (var c = 0; c < cn; c++) {
          var cl = clips[c];
          arr.push({
            trackIndex: t,
            name: safe(function () { return String(cl.name || ''); }, ''),
            startSeconds: safe(function () { return cl.start.seconds; }, null),
            endSeconds: safe(function () { return cl.end.seconds; }, null),
            inPointSeconds: safe(function () { return cl.inPoint.seconds; }, null),
            outPointSeconds: safe(function () { return cl.outPoint.seconds; }, null)
          });
        }
      }
    } catch (e) {}
    return arr;
  }
  function endSecondsOf(seq) {
    // seq.end is documented as a tick string, but some versions return a Time object.
    try {
      var e = seq.end;
      if (e && typeof e === 'object' && typeof e.seconds === 'number') { return e.seconds; }
      if (typeof e === 'string' || typeof e === 'number') { return Number(e) / TICKS_PER_SECOND; }
    } catch (err) {}
    return 0;
  }
  function trackEndSeconds(seq) {
    var maxEnd = 0;
    try {
      var clips = seq.videoTracks[0].clips;
      var n = countColl(clips);
      for (var i = 0; i < n; i++) {
        var cl = clips[i];
        var e = 0;
        try { e = cl.end.seconds; } catch (e1) {
          try { e = cl.start.seconds + cl.duration.seconds; } catch (e2) { e = 0; }
        }
        if (e > maxEnd) { maxEnd = e; }
      }
    } catch (err2) {}
    return maxEnd;
  }

  // Safety: never replace an already-open project.
  var activePath = '';
  try {
    if (app.project) { activePath = String(app.project.path || ''); }
  } catch (eActive) { activePath = ''; }
  if (activePath) {
    throw new Error('PROJECT_ALREADY_OPEN: ' + activePath + ' ; smoke_edit refuses to create a new project while another project is open.');
  }

  if (!args.projectPath) { throw new Error('MISSING_ARG: projectPath'); }
  if (!args.outputPath) { throw new Error('MISSING_ARG: outputPath'); }
  if (!args.sequencePresetPath) { throw new Error('MISSING_ARG: sequencePresetPath'); }
  if (!args.exportPresetPath) { throw new Error('MISSING_ARG: exportPresetPath'); }
  if (!args.clips || !args.clips.length) { throw new Error('MISSING_ARG: clips'); }

  var projectFile = new File(args.projectPath);
  if (projectFile.exists) {
    throw new Error('PROJECT_EXISTS: ' + args.projectPath + ' ; refuse to overwrite an existing project.');
  }
  if (!(new File(args.sequencePresetPath)).exists) { throw new Error('SEQUENCE_PRESET_NOT_FOUND: ' + args.sequencePresetPath); }
  if (!(new File(args.exportPresetPath)).exists) { throw new Error('EXPORT_PRESET_NOT_FOUND: ' + args.exportPresetPath); }

  for (var ci = 0; ci < args.clips.length; ci++) {
    if (!(new File(args.clips[ci])).exists) { throw new Error('CLIP_NOT_FOUND: ' + args.clips[ci]); }
  }

  // 1. New project
  var newOk = false;
  try { newOk = app.newProject(args.projectPath); } catch (eNew) { throw new Error('NEW_PROJECT_FAILED: ' + String(eNew)); }
  if (newOk === false) { throw new Error('NEW_PROJECT_FAILED: app.newProject returned false'); }
  var project = app.project;
  if (!project) { throw new Error('NEW_PROJECT_FAILED: app.project is null'); }
  out.steps.push('newProject');

  // 2. Import clips
  var imported = false;
  try { imported = project.importFiles(args.clips, true, project.rootItem, false); } catch (eImport) { throw new Error('IMPORT_FAILED: ' + String(eImport)); }
  if (imported === false) { throw new Error('IMPORT_FAILED: project.importFiles returned false'); }
  out.steps.push('importFiles');

  var items = [];
  for (var i = 0; i < args.clips.length; i++) {
    var target = normPath(args.clips[i]);
    var item = walkFind(project.rootItem, target, 0);
    if (!item) { throw new Error('IMPORT_ITEM_NOT_FOUND: ' + args.clips[i]); }
    items.push(item);
  }
  out.importedCount = items.length;

  // 3. Create 1920x1080 sequence from the bundled preset.
  //    Project.newSequence(name, presetPath) is the documented preset-based constructor.
  var seq = null;
  if (typeof project.newSequence === 'function') {
    try { seq = project.newSequence(args.sequenceName, args.sequencePresetPath); } catch (eSeq) { throw new Error('CREATE_SEQUENCE_FAILED: ' + String(eSeq)); }
  } else {
    throw new Error('CREATE_SEQUENCE_UNSUPPORTED: project.newSequence is not available');
  }
  if (!seq) { throw new Error('CREATE_SEQUENCE_FAILED: returned null'); }
  out.steps.push('createSequence');

  // Open it so that export uses a valid active sequence as well.
  try { project.openSequence(seq.sequenceID); } catch (eOpen) { out.openSequenceWarning = String(eOpen); }
  try { if (app.project.activeSequence) { seq = app.project.activeSequence; } } catch (eActiveSeq) {}

  // 4. Place clips back-to-back with hard cuts on V1 / A1.
  var placement = [];
  var cursorSeconds = 0;
  for (var k = 0; k < items.length; k++) {
    var beforeEnd = Math.max(endSecondsOf(seq), trackEndSeconds(seq));
    var time = new Time();
    time.seconds = cursorSeconds;
    var inserted = false;
    var insertError = '';
    var method = 'sequence.insertClip';
    if (typeof seq.insertClip === 'function') {
      try { inserted = seq.insertClip(items[k], time, 0, 0); } catch (eIns) { insertError = String(eIns); }
    }
    if (!inserted) {
      var overwriteError = '';
      if (typeof seq.overwriteClip === 'function') {
        try { inserted = seq.overwriteClip(items[k], time); if (inserted) { method = 'sequence.overwriteClip'; } } catch (eOw) { overwriteError = String(eOw); }
      }
      if (!inserted) {
        var trackInsertError = '';
        try {
          inserted = seq.videoTracks[0].insertClip(items[k], time);
          if (inserted) {
            method = 'videoTracks[0].insertClip';
            try { if (seq.audioTracks && seq.audioTracks.numItems > 0) { seq.audioTracks[0].insertClip(items[k], time); method += '+audioTracks[0].insertClip'; } } catch (eAud) { }
          }
        } catch (eTrack) { trackInsertError = String(eTrack); }
        if (!inserted) {
          throw new Error('INSERT_CLIP_FAILED: clip ' + k + ' (' + args.clips[k] + ') insertError=' + insertError + ' overwriteError=' + overwriteError + ' trackInsertError=' + trackInsertError);
        }
      }
    }
    var afterEnd = Math.max(endSecondsOf(seq), trackEndSeconds(seq));
    placement.push({ clipIndex: k, method: method, insertTimeSeconds: cursorSeconds, beforeEndSeconds: beforeEnd, afterEndSeconds: afterEnd });
    if (afterEnd <= cursorSeconds + 0.001) {
      throw new Error('TIMELINE_DID_NOT_ADVANCE after inserting clip ' + k + ' (' + args.clips[k] + '); cursor=' + cursorSeconds + ' end=' + afterEnd);
    }
    cursorSeconds = afterEnd;
  }
  out.steps.push('insertClips');
  out.placement = placement;

  // 5. Read back sequence settings.
  var settings = safe(function () { return seq.getSettings(); }, null);
  out.sequence = {
    name: safe(function () { return String(seq.name || ''); }, ''),
    id: safe(function () { return String(seq.sequenceID || ''); }, ''),
    width: safe(function () { return seq.frameSizeHorizontal; }, null),
    height: safe(function () { return seq.frameSizeVertical; }, null),
    timebaseTicksPerFrame: safe(function () { return String(seq.timebase); }, ''),
    fpsEstimate: safe(function () { return TICKS_PER_SECOND / Number(seq.timebase); }, null),
    endSeconds: safe(function () { return Math.max(endSecondsOf(seq), trackEndSeconds(seq)); }, null),
    videoTrackCount: safe(function () { return countColl(seq.videoTracks); }, null),
    audioTrackCount: safe(function () { return countColl(seq.audioTracks); }, null),
    clips: collectVideoClips(seq)
  };
  if (settings) {
    out.sequence.settings = {
      videoFrameWidth: safe(function () { return settings.videoFrameWidth; }, null),
      videoFrameHeight: safe(function () { return settings.videoFrameHeight; }, null),
      videoFieldType: safe(function () { return String(settings.videoFieldType); }, ''),
      videoDisplayFormat: safe(function () { return String(settings.videoDisplayFormat); }, '')
    };
  }
  if (out.sequence.clips.length !== items.length) {
    out.clipCountWarning = 'expected ' + items.length + ' clips on video tracks, found ' + out.sequence.clips.length;
  }

  // 6. Save .prproj
  var saveReturn = null;
  try { saveReturn = project.save(); } catch (eSave) { throw new Error('SAVE_PROJECT_FAILED: ' + String(eSave)); }
  out.saveReturn = saveReturn === null || typeof saveReturn === 'undefined' ? null : saveReturn;
  var savedFile = new File(args.projectPath);
  if (!savedFile.exists || savedFile.length <= 0) {
    throw new Error('SAVE_PROJECT_FAILED: project file missing or empty after save: ' + args.projectPath);
  }
  out.steps.push('saveProject');
  out.projectPath = args.projectPath;
  out.projectBytes = savedFile.length;

  // 7. Export H.264 mp4 directly from Premiere.
  if (args.skipExport === true) {
    out.exported = false;
    out.steps.push('exportSkipped');
    out.sequence = { name: out.sequence.name, id: out.sequence.id, width: out.sequence.width, height: out.sequence.height, endSeconds: out.sequence.endSeconds };
  } else {
    var exportReturn = null;
    var exportThrow = '';
    try { exportReturn = seq.exportAsMediaDirect(args.outputPath, args.exportPresetPath, 0); } catch (eExport) { exportThrow = String(eExport); }
    if (exportThrow) { throw new Error('EXPORT_FAILED: ' + exportThrow + ' | exportReturn=' + exportReturn); }
    out.exportReturn = exportReturn === null || typeof exportReturn === 'undefined' ? null : String(exportReturn);
    var exportedFile = new File(args.outputPath);
    if (!exportedFile.exists || exportedFile.length <= 0) {
      throw new Error('EXPORT_FAILED: output missing or empty; exportReturn=' + exportReturn);
    }
    out.exported = true;
    out.outputPath = args.outputPath;
    out.outputBytes = exportedFile.length;
    out.steps.push('export');
  }

  return __dshJson(out);
