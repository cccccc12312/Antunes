// Android 9 (API 28) / older WebView runtime polyfills and boot guard (pure ES5).
(function () {
  if (typeof Object.hasOwn !== 'function') {
    Object.hasOwn = function (obj, prop) {
      if (obj == null) throw new TypeError('Cannot convert undefined or null to object');
      return Object.prototype.hasOwnProperty.call(Object(obj), prop);
    };
  }
  if (typeof String.prototype.replaceAll !== 'function') {
    String.prototype.replaceAll = function (search, replacement) {
      var str = String(this);
      if (search instanceof RegExp) {
        if (!search.global) throw new TypeError('replaceAll must be called with a global RegExp');
        return str.replace(search, replacement);
      }
      var s = String(search);
      if (typeof replacement === 'function') {
        var re = new RegExp(s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'), 'g');
        return str.replace(re, replacement);
      }
      return str.split(s).join(String(replacement));
    };
  }
  if (typeof String.prototype.matchAll !== 'function') {
    String.prototype.matchAll = function (regex) {
      var str = String(this);
      var flags = regex instanceof RegExp ? regex.flags : 'g';
      if (flags.indexOf('g') === -1) throw new TypeError('matchAll must be called with a global RegExp');
      var re = new RegExp(regex instanceof RegExp ? regex.source : String(regex), flags);
      var out = [];
      var m;
      while ((m = re.exec(str)) !== null) {
        out.push(m);
        if (m[0] === '') re.lastIndex++;
      }
      return out;
    };
  }
  if (typeof Object.fromEntries !== 'function') {
    Object.fromEntries = function (entries) {
      var obj = {};
      if (!entries) return obj;
      var arr = Array.from(entries);
      for (var i = 0; i < arr.length; i++) {
        var pair = arr[i];
        if (pair && pair.length >= 2) obj[pair[0]] = pair[1];
      }
      return obj;
    };
  }
  if (typeof Promise !== 'undefined' && typeof Promise.allSettled !== 'function') {
    Promise.allSettled = function (promises) {
      return Promise.all(Array.from(promises).map(function (p) {
        return Promise.resolve(p).then(
          function (value) { return { status: 'fulfilled', value: value }; },
          function (reason) { return { status: 'rejected', reason: reason }; }
        );
      }));
    };
  }
  if (typeof Array.prototype.flat !== 'function') {
    Array.prototype.flat = function (depth) {
      var d = depth === undefined ? 1 : Number(depth);
      return (function flatten(arr, level) {
        var res = [];
        for (var i = 0; i < arr.length; i++) {
          if (i in arr) {
            var item = arr[i];
            if (Array.isArray(item) && level > 0) {
              res = res.concat(flatten(item, level - 1));
            } else {
              res.push(item);
            }
          }
        }
        return res;
      })(this, d);
    };
  }
  if (typeof Array.prototype.flatMap !== 'function') {
    Array.prototype.flatMap = function (fn, thisArg) {
      return this.map(fn, thisArg).flat(1);
    };
  }
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID !== 'function') {
    crypto.randomUUID = function () {
      var bytes = new Uint8Array(16);
      if (typeof crypto.getRandomValues === 'function') {
        crypto.getRandomValues(bytes);
      } else {
        for (var i = 0; i < 16; i++) bytes[i] = Math.floor(Math.random() * 256);
      }
      bytes[6] = (bytes[6] & 0x0f) | 0x40;
      bytes[8] = (bytes[8] & 0x3f) | 0x80;
      var hex = [];
      for (var j = 0; j < 16; j++) hex.push((bytes[j] + 0x100).toString(16).slice(1));
      return hex.slice(0, 4).join('') + '-' + hex.slice(4, 6).join('') + '-' +
        hex.slice(6, 8).join('') + '-' + hex.slice(8, 10).join('') + '-' + hex.slice(10, 16).join('');
    };
  }
  if (typeof Element !== 'undefined' && typeof Element.prototype.animate !== 'function') {
    Element.prototype.animate = function () {
      var anim = {
        onfinish: null,
        oncancel: null,
        cancel: function () {},
        finish: function () {}
      };
      setTimeout(function () {
        if (typeof anim.onfinish === 'function') anim.onfinish();
      }, 0);
      return anim;
    };
  }

  var bootError = '';
  window.addEventListener('error', function (ev) {
    if (!bootError && ev && ev.message) bootError = String(ev.message);
  });
  window.addEventListener('unhandledrejection', function (ev) {
    if (!bootError && ev && ev.reason) {
      bootError = String(ev.reason.message || ev.reason);
    }
  });
  window.addEventListener('DOMContentLoaded', function () {
    setTimeout(function () {
      var page = document.getElementById('page');
      var chrome = document.getElementById('chrome');
      if (page && !page.children.length && (!chrome || !chrome.children.length)) {
        var m = navigator.userAgent.match(/Chrome\/(\d+)/);
        var ver = m ? parseInt(m[1], 10) : 0;
        var hint = ver && ver < 80
          ? '当前系统 WebView 版本过旧（Chrome ' + ver + '），请在应用商店更新 Android System WebView 后重启应用。'
          : '页面初始化失败：' + (bootError || '未知脚本错误');
        page.innerHTML = '<div style="padding:72px 24px;text-align:center;color:#666;font-size:15px;line-height:1.7;">' +
          '<p style="font-size:17px;font-weight:600;color:#222;margin-bottom:10px;">无法启动界面</p>' +
          '<p>' + hint + '</p></div>';
      }
    }, 2500);
  });
})();
