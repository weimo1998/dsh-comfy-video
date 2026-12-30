  var out = {
    ok: true,
    message: 'pong from Premiere ExtendScript',
    echo: __DSH_ARGS__,
    appVersion: '',
    hasProject: false,
    projectPath: '',
    activeSequence: ''
  };
  try { out.appVersion = String(app.version); } catch (e) {}
  try {
    if (app.project) {
      out.hasProject = true;
      out.projectPath = String(app.project.path || '');
      if (app.project.activeSequence) { out.activeSequence = String(app.project.activeSequence.name || ''); }
    }
  } catch (e2) { out.projectError = String(e2); }
  return __dshJson(out);
