import Foundation

/// 页面悬浮窗屏蔽（全局生效）：
///  0 关 / 1 智能（贴边 + 小面积 + 高 z-index）/ 2 严格（贴边固定即隐藏）/ 3 自选（点选记录）
enum BrowserOverlayBlocker {
    static func script(mode: Int, selectors: [String]) -> String {
        guard mode > 0 else { return "" }
        let selectorJSON: String = {
            guard let data = try? JSONSerialization.data(withJSONObject: selectors),
                  let text = String(data: data, encoding: .utf8) else { return "[]" }
            return text
        }()
        return """
        (function(){
          var MODE = \(mode);
          var PICKED = \(selectorJSON);
          function sig(el){
            try{
              var r = el.getBoundingClientRect();
              var cls = (el.className && typeof el.className === 'string') ? el.className.trim().split(/\\s+/)[0] : '';
              return el.tagName.toLowerCase() + (cls ? ('.' + cls) : '') + '|' +
                     Math.round(r.width) + 'x' + Math.round(r.height);
            }catch(e){ return ''; }
          }
          function isFixed(el){
            try{
              var s = getComputedStyle(el);
              return s.position === 'fixed' || s.position === 'sticky';
            }catch(e){ return false; }
          }
          function isDangerous(el){
            try{
              if (el.querySelector && el.querySelector('video,audio,input,textarea,select')) return true;
              var cls = (el.className && typeof el.className === 'string') ? el.className : '';
              if (/player|control|subtitle|danmaku|progress|volume|seek/i.test(cls)) return true;
            }catch(e){}
            return false;
          }
          function hide(el){
            try{
              el.style.setProperty('visibility','hidden','important');
              el.setAttribute('data-hg-hidden','1');
            }catch(e){}
          }
          function apply(){
            var vw = window.innerWidth, vh = window.innerHeight;
            var nodes = document.querySelectorAll('div,section,aside,ins,a,button,span');
            var limit = Math.min(nodes.length, 1600);
            for (var i = 0; i < limit; i++){
              var el = nodes[i];
              if (el.getAttribute('data-hg-hidden')) continue;
              if (isDangerous(el)) continue;
              var s = sig(el);
              if (s && PICKED.indexOf(s) >= 0){ hide(el); continue; }
              if (!isFixed(el)) continue;
              var r = el.getBoundingClientRect();
              if (r.width < 24 || r.height < 24) continue;
              var area = (r.width * r.height) / Math.max(1, vw * vh);
              var edge = (r.left < 48) || (r.right > vw - 48) || (r.top < 48) || (r.bottom > vh - 48);
              var z = parseInt(getComputedStyle(el).zIndex) || 0;
              var hit = (MODE === 1) ? (area < 0.2 && edge && z >= 1000)
                                    : (area < 0.35 && edge);
              if (hit) hide(el);
            }
          }
          apply();
          var timer = null;
          try{
            new MutationObserver(function(){
              clearTimeout(timer);
              timer = setTimeout(apply, 350);
            }).observe(document.documentElement, { childList: true, subtree: true });
          }catch(e){}
          if (MODE === 3){
            document.addEventListener('click', function(e){
              if (!window.__hgPickOn) return;
              var el = e.target;
              if (!el) return;
              e.preventDefault();
              e.stopPropagation();
              var s = sig(el);
              if (s && window.webkit && window.webkit.messageHandlers.overlayPick){
                window.webkit.messageHandlers.overlayPick.postMessage(s);
              }
              hide(el);
            }, true);
            window.__hgPickOn = true;
          }
        })();
        """
    }
}
