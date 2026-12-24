import SwiftUI
import WebKit

/// 유튜브가 로그인 안 한 요청을 거절할 때(VPN 주소의 봇 확인) 쓰는 대체 재생:
/// 내 로그인 그대로 유튜브 웹 플레이어(m.youtube.com)를 띄워서 튼다.
@MainActor final class WebPlayer: NSObject, WKScriptMessageHandler {
    struct State { var time, duration: Double; var paused, ended, ad, started: Bool }

    let view: WKWebView
    var onState: ((State) -> Void)?
    /// 잠금 화면에 보일 곡 정보 (노래를 틀 때만. 영상은 유튜브 것 그대로)
    var info: (title: String, artist: String, art: String)?
    /// 잠금 화면 버튼: play · pause · next · prev · seek
    var onCommand: ((String, Double) -> Void)?
    /// 마지막 상태가 재생 중이었는지 (화면을 끄면 웹이 멈추므로 다시 틀 때 본다)
    private var playing = false
    private var started = false
    private var loads = 0

    private final class Relay: NSObject, WKScriptMessageHandler {
        weak var to: WebPlayer?
        func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) { to?.userContentController(c, didReceive: m) }
    }

    private static let script = """
    (function(){
      if (window.__mg) return;
      var mg = window.__mg = { started: false, hold: false, owned: false };
      // 유튜브가 잠금 화면에 제 정보와 10초 버튼을 덮어쓰지 못하게 (노래일 때만)
      try {
        var ms = navigator.mediaSession, proto = Object.getPrototypeOf(ms);
        var setAction = proto.setActionHandler.bind(ms), meta = Object.getOwnPropertyDescriptor(proto, 'metadata');
        ms.setActionHandler = function(a, h){ if (!mg.owned) setAction(a, h); };
        Object.defineProperty(ms, 'metadata', { configurable: true, get: function(){ return meta.get.call(ms); },
          set: function(v){ if (!mg.owned) meta.set.call(ms, v); } });
        mg.info = function(title, artist, art){
          mg.owned = true;
          meta.set.call(ms, new MediaMetadata({ title: title, artist: artist, artwork: art ? [{ src: art }] : [] }));
          var send = function(c, at){ window.webkit.messageHandlers.mg.postMessage({ cmd: c, at: at || 0 }); };
          setAction('play', function(){ send('play'); });
          setAction('pause', function(){ send('pause'); });
          setAction('nexttrack', function(){ send('next'); });
          setAction('previoustrack', function(){ send('prev'); });
          setAction('seekto', function(d){ send('seek', d.seekTime); });
          setAction('seekbackward', null);
          setAction('seekforward', null);
        };
      } catch (e) {}
      // 화면이 꺼지거나 앱을 나가도 웹이 스스로 멈추지 않게
      try {
        Object.defineProperty(document, 'hidden', { get: function(){ return false; } });
        Object.defineProperty(document, 'visibilityState', { get: function(){ return 'visible'; } });
        ['visibilitychange','webkitvisibilitychange'].forEach(function(n){ window.addEventListener(n, function(e){ e.stopImmediatePropagation(); }, true); });
      } catch (e) {}
      // 유튜브 페이지에서 플레이어만 꽉 차게
      var css = '#player-container-id,.player-container{position:fixed!important;top:0!important;left:0!important;width:100vw!important;height:100vh!important;max-height:none!important;padding:0!important;margin:0!important;z-index:2147483000!important;background:#000!important}' +
        '#player,#movie_player,.html5-video-player,.html5-video-container{width:100%!important;height:100%!important}' +
        'video{width:100%!important;height:100%!important;top:0!important;left:0!important;object-fit:contain!important}' +
        'html,body{overflow:hidden!important;background:#000!important}';
      setInterval(function(){
        if (!document.getElementById('mgcss') && document.documentElement) {
          var s = document.createElement('style'); s.id = 'mgcss'; s.textContent = css; document.documentElement.appendChild(s);
        }
        var v = document.querySelector('video'); if (!v) return;
        var p = document.getElementById('movie_player'), ad = !!(p && p.classList.contains('ad-showing'));
        // 영상이 화면보다 크게 잡혀 잘리는 일이 있어 화면 크기에 맞춘다
        if (v.clientHeight !== innerHeight || v.clientWidth !== innerWidth) {
          v.style.setProperty('width', innerWidth + 'px', 'important');
          v.style.setProperty('height', innerHeight + 'px', 'important');
        }
        // 유튜브 모바일 웹은 소리를 끄고 자동 재생한다 → 계속 켜 준다
        if (!mg.sound || v.muted) {
          if (p && p.unMute) { p.unMute(); if (p.setVolume) p.setVolume(100); }
          v.muted = false; v.volume = 1; mg.sound = true;
        }
        if (!mg.started && !mg.hold) { if (v.paused) { var r = v.play(); if (r) r.catch(function(){}); } }
        // 처음에 받아 놓고도 0초에서 안 넘어가면 살짝 건너뛴다 (첫 조각 앞의 빈틈)
        if (!mg.started && !mg.hold && !ad && v.readyState < 3 && v.buffered.length && v.buffered.end(0) > v.currentTime + 2) {
          mg.stuck = (mg.stuck || 0) + 1;
          if (mg.stuck % 8 === 0) v.currentTime = Math.max(v.currentTime, v.buffered.start(0)) + 0.1;
        }
        if (!v.paused && v.currentTime > 0) mg.started = true;
        window.webkit.messageHandlers.mg.postMessage({ t: v.currentTime || 0, d: isFinite(v.duration) ? v.duration : 0, p: v.paused, e: v.ended && !ad, ad: ad, s: mg.started, m: mg.owned });
      }, 250);
    })();
    """

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()          // 앱에서 한 유튜브 로그인 그대로
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsPictureInPictureMediaPlayback = true
        config.defaultWebpagePreferences.preferredContentMode = .mobile
        let relay = Relay()
        config.userContentController.add(relay, name: "mg")
        config.userContentController.addUserScript(WKUserScript(source: Self.script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        view = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 180), configuration: config)
        view.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1"
        view.isOpaque = false
        view.backgroundColor = .black
        view.scrollView.backgroundColor = .black
        view.scrollView.isScrollEnabled = false
        super.init()
        relay.to = self
        NotificationCenter.default.addObserver(self, selector: #selector(entered), name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    @objc private func entered() {
        guard playing else { return }
        Task {
            for delay in [200, 800] {
                try? await Task.sleep(for: .milliseconds(delay))
                if playing { run("var v=document.querySelector('video'); if(v&&v.paused) v.play()") }
            }
        }
    }

    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        guard let d = m.body as? [String: Any] else { return }
        if let cmd = d["cmd"] as? String { onCommand?(cmd, d["at"] as? Double ?? 0); return }
        if let info, d["m"] as? Bool == false,
           let j = try? JSONSerialization.data(withJSONObject: [info.title, info.artist, info.art]) {
            run("window.__mg&&window.__mg.info&&window.__mg.info(...\(String(decoding: j, as: UTF8.self)))")
        }
        let s = State(time: d["t"] as? Double ?? 0, duration: d["d"] as? Double ?? 0, paused: d["p"] as? Bool ?? true,
                      ended: d["e"] as? Bool ?? false, ad: d["ad"] as? Bool ?? false, started: d["s"] as? Bool ?? false)
        // 화면을 끈 직후 웹이 잠깐 멈춘 것은 '내가 멈춤'으로 치지 않는다
        if UIApplication.shared.applicationState == .active { playing = !s.paused }
        if s.started { started = true }
        onState?(s)
    }

    /// 노래용: 화면에 안 보이게 띄워 둔다 (창에 붙어 화면에 그려져야 재생이 된다)
    func attachHidden() {
        let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        guard let window, view.window == nil else { return }
        view.frame = CGRect(x: 0, y: window.bounds.height - 180, width: 320, height: 180)
        view.alpha = 0.012                       // 맨 뒤에 숨기면 웹이 화면을 그리지 않는다 → 거의 투명하게 맨 위에
        view.isUserInteractionEnabled = false
        window.addSubview(view)
    }

    func load(_ id: String, at: Double) {
        playing = false
        started = false
        loads += 1
        attachHidden()   // 창에 붙기 전에 열면 플레이어가 로딩에서 멈춘다 (영상 화면이 곧 가져간다)
        let turn = loads
        Task {
            try? await Task.sleep(for: .seconds(15))
            if turn == loads, !started { view.reload() }   // 로딩이 멈춘 채면 한 번 다시
        }
        let t = at > 1 ? "&t=\(Int(at))s" : ""
        if let u = URL(string: "https://m.youtube.com/watch?v=\(id)\(t)") { view.load(URLRequest(url: u)) }
    }

    private func run(_ js: String) { view.evaluateJavaScript(js, completionHandler: nil) }
    func play() { playing = true; run("window.__mg&&(window.__mg.hold=false); var v=document.querySelector('video'); if(v) v.play()") }
    func pause() { playing = false; run("window.__mg&&(window.__mg.hold=true); var v=document.querySelector('video'); if(v) v.pause()") }
    func seek(_ t: Double) { run("var v=document.querySelector('video'); if(v) v.currentTime=\(max(0, t))") }
    func stop() {
        onState = nil; onCommand = nil; info = nil; playing = false; loads += 1
        view.stopLoading()
        view.loadHTMLString("", baseURL: nil)
        view.removeFromSuperview()
    }
}

/// 영상 화면·작은 창에 웹 플레이어를 끼운다. 같은 웹 뷰를 옮겨 다니므로 active 인 쪽만 가져간다
struct WebVideoView: UIViewRepresentable {
    let player: WebPlayer
    var active = true
    final class Box: UIView {
        override func layoutSubviews() { super.layoutSubviews(); subviews.forEach { $0.frame = bounds } }
    }
    func makeUIView(context: Context) -> Box { Box() }
    func updateUIView(_ box: Box, context: Context) {
        guard active, player.view.superview !== box else { return }
        player.view.removeFromSuperview()
        player.view.alpha = 1
        player.view.isUserInteractionEnabled = true
        player.view.frame = box.bounds
        box.addSubview(player.view)
        box.setNeedsLayout()
    }
}
