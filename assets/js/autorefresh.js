document.addEventListener('DOMContentLoaded', function () {
  'use strict';

  var container = document.getElementById('calendar-refresh');
  if (!container) return;

  var url = container.dataset.refreshUrl;
  var banner = document.getElementById('session-expired-banner');

  var PERIOD = 60000;
  var lastRefresh = Date.now();
  var timer = null;

  function refresh() {
    lastRefresh = Date.now();
    fetch(url + location.search, { credentials: 'same-origin', cache: 'no-store' })
      .then(function (res) {
        if (res.status === 401) {
          if (banner) banner.hidden = false;
          return Promise.reject(401);
        }
        return res.ok ? res.text() : Promise.reject(res.status);
      })
      .then(function (html) {
        var openMenus = Array.prototype.map.call(
          container.querySelectorAll('details.em-manage[open][data-event-id]'),
          function (d) { return d.dataset.eventId; });
        container.innerHTML = html;
        openMenus.forEach(function (id) {
          var d = container.querySelector('details.em-manage[data-event-id="' + CSS.escape(id) + '"]');
          if (d) d.open = true;
        });
        if (window.refreshOpenEventPopup) window.refreshOpenEventPopup();
      })
      .catch(function () { /* skip this refresh; the next interval will retry */ });
  }

  function startTimer() {
    if (timer) clearInterval(timer);
    timer = setInterval(refresh, PERIOD);
  }

  /* Browsers throttle or suspend timers in background tabs, so a tab that has
     been hidden for a while can show stale data and still be waiting on its
     interval. When the tab becomes visible again (or is restored from the
     back/forward cache), refresh right away if the data is stale and restart
     the interval from now. */
  function refreshIfStale() {
    if (document.visibilityState !== 'visible') return;
    if (Date.now() - lastRefresh >= PERIOD) {
      refresh();
      startTimer();
    }
  }

  document.addEventListener('visibilitychange', refreshIfStale);
  window.addEventListener('pageshow', function (e) { if (e.persisted) refreshIfStale(); });

  /* a discarded tab can be reloaded from the browser's cache with old data in
     the page, so refresh right away on load */
  refresh();
  startTimer();
});
