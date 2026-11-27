/* pre.js - persistent storage of the web build. /persist is an IDBFS mount (IndexedDB): it is loaded before the
 * game starts, and written back after the game changed a file (web_sys.c calls Module.acFsDirty). */

Module.preRun = Module.preRun || [];
Module.preRun.push(function () {
  if (window.acBlocked) {
    addRunDependency('ac-unsupported');     // set by the page when WebAssembly or WebGL 2 is missing
    return;
  }
  FS.mkdir('/persist');
  FS.mount(IDBFS, {}, '/persist');
  addRunDependency('ac-idbfs');
  FS.syncfs(true, function (err) {
    if (err) {
      console.error('IDBFS load failed:', err);
      if (window.acFatal) window.acFatal('IndexedDB indisponible, les sauvegardes ne seront pas conservées (' + err + ')');
    }
    removeRunDependency('ac-idbfs');
  });
});

(function () {
  var timer = null;       // pending throttled sync
  var syncing = false;    // a syncfs call is in flight
  var again = false;      // a sync was requested while one was in flight

  Module.acFsSyncNow = function () {
    if (timer !== null) {
      clearTimeout(timer);
      timer = null;
    }
    if (syncing) {
      again = true;
      return;
    }
    syncing = true;
    FS.syncfs(false, function (err) {
      syncing = false;
      if (err) {
        console.error('IDBFS save failed:', err);
        if (window.acFatal) window.acFatal('la sauvegarde dans le navigateur a échoué (' + err + ')');
      }
      if (again) {
        again = false;
        Module.acFsSyncNow();
      }
    });
  };

  // At most one sync, one second after the first change since the previous sync.
  Module.acFsDirty = function () {
    if (timer === null) timer = setTimeout(Module.acFsSyncNow, 1000);
  };

  window.addEventListener('pagehide', function () { Module.acFsSyncNow(); });
  document.addEventListener('visibilitychange', function () {
    if (document.visibilityState === 'hidden') Module.acFsSyncNow();
  });
})();
