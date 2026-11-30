document.addEventListener('DOMContentLoaded', function () {
  'use strict';

  var container = document.getElementById('calendar-refresh');
  if (!container) return;

  var url = container.dataset.refreshUrl;
  var banner = document.getElementById('session-expired-banner');

  function refresh() {
    fetch(url + location.search, { credentials: 'same-origin' })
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

  setInterval(refresh, 60000);
});
