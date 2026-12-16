/// 内置 Web 控制台页面（v1.8.0）。
///
/// ⚠️ 本文件由 tools/gen_console.sh 从 windows_app/ui/index.html 生成，请勿手改。
/// 双端共用同一份控制台，改 UI 只改 windows_app/ui/index.html，再重新生成。
const String qtConsoleHtml = r'''<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>qtlink · 控制台</title>
<style>
:root{
  --bg:#0F172A; --card:#1E293B; --line:#334155;
  --indigo:#4F46E5; --cyan:#06B6D4; --text:#E2E8F0; --dim:#94A3B8;
  --ok:#22C55E; --warn:#F59E0B; --err:#EF4444;
}
*{box-sizing:border-box}
body{
  margin:0;background:var(--bg);color:var(--text);
  font-family:-apple-system,"Segoe UI","Microsoft YaHei",sans-serif;
  font-size:15px;line-height:1.6;
}
header{
  padding:20px 24px;border-bottom:1px solid var(--line);
  display:flex;align-items:center;gap:12px;flex-wrap:wrap;
  background:linear-gradient(120deg,rgba(79,70,229,.18),rgba(6,182,212,.10));
}
header h1{margin:0;font-size:19px;font-weight:700;letter-spacing:.5px}
header .brand{
  width:10px;height:10px;border-radius:50%;background:var(--cyan);
  box-shadow:0 0 10px var(--cyan);
}
header .meta{margin-left:auto;color:var(--dim);font-size:13px}
.wrap{max-width:1080px;margin:0 auto;padding:22px 20px 60px}
.card{
  background:var(--card);border:1px solid var(--line);border-radius:14px;
  padding:18px 20px;margin-bottom:18px;
}
.card h2{
  margin:0 0 14px;font-size:15px;font-weight:600;color:var(--cyan);
  display:flex;align-items:center;gap:8px;
}
.card h2 .n{
  font-size:12px;color:var(--dim);font-weight:400;
}
table{width:100%;border-collapse:collapse;font-size:14px}
th,td{text-align:left;padding:9px 8px;border-bottom:1px solid var(--line)}
th{color:var(--dim);font-weight:500;font-size:13px}
tr:last-child td{border-bottom:none}
code{
  background:rgba(255,255,255,.06);padding:2px 6px;border-radius:5px;
  font-family:ui-monospace,Consolas,monospace;font-size:13px;
}
.dot{display:inline-block;width:8px;height:8px;border-radius:50%;margin-right:6px}
.dot.on{background:var(--ok);box-shadow:0 0 8px var(--ok)}
.dot.off{background:#475569}
.btn{
  border:none;border-radius:9px;padding:9px 16px;cursor:pointer;
  font-size:14px;font-weight:600;color:#fff;background:var(--indigo);
  transition:filter .15s,transform .06s;
}
.btn:hover{filter:brightness(1.12)}
.btn:active{transform:translateY(1px)}
.btn.ghost{background:transparent;border:1px solid var(--line);color:var(--text)}
.btn:disabled{opacity:.5;cursor:not-allowed}
.row{display:flex;gap:10px;flex-wrap:wrap;align-items:center}
#drop{
  border:2px dashed var(--line);border-radius:12px;padding:28px 18px;
  text-align:center;color:var(--dim);transition:.16s;cursor:pointer;
}
#drop.hot{border-color:var(--cyan);background:rgba(6,182,212,.08);color:var(--text)}
#drop b{color:var(--text)}
.bar{
  height:8px;border-radius:99px;background:#0b1220;overflow:hidden;margin-top:10px;
}
.bar>i{
  display:block;height:100%;width:0;border-radius:99px;
  background:linear-gradient(90deg,var(--indigo),var(--cyan));transition:width .2s;
}
#log{
  max-height:230px;overflow:auto;font-family:ui-monospace,Consolas,monospace;
  font-size:12.5px;line-height:1.75;color:var(--dim);
  background:#0b1220;border-radius:10px;padding:12px 14px;
}
#log .ok{color:var(--ok)}
#log .err{color:var(--err)}
#log .warn{color:var(--warn)}
.muted{color:var(--dim);font-size:13px}
.pill{
  display:inline-block;padding:2px 9px;border-radius:99px;font-size:12px;
  background:rgba(6,182,212,.14);color:var(--cyan);margin-left:8px;
}
</style>
</head>
<body>
<header>
  <span class="brand"></span>
  <h1>qtlink 控制台 <span class="pill">Windows</span></h1>
  <span class="meta" id="hdr">连接中…</span>
</header>

<div class="wrap">

  <div class="card">
    <h2>本机 <span class="n">这台电脑的组网身份</span></h2>
    <table>
      <tr><th style="width:110px">设备名</th><td id="me-name">—</td></tr>
      <tr><th>局域网地址</th><td id="me-ips">—</td></tr>
      <tr><th>服务端口</th><td><code id="me-port">—</code></td></tr>
      <tr><th>组网地址</th><td><code id="me-mesh">—</code></td></tr>
      <tr><th>共享目录</th><td><span id="me-dir" class="muted">—</span>
          <button class="btn ghost" id="btn-open" style="margin-left:10px;padding:5px 12px;font-size:13px">打开</button></td></tr>
    </table>
  </div>

  <div class="card">
    <h2>附近设备 <span class="n" id="peer-count"></span>
      <button class="btn ghost" id="btn-scan" style="margin-left:auto;padding:6px 14px;font-size:13px">重新查找</button>
    </h2>
    <div id="share-status" class="muted" style="margin-bottom:10px;font-size:12.5px;line-height:1.8">正在读取共享代理状态…</div>
    <table>
      <thead><tr><th style="width:34px"></th><th>设备</th><th>地址</th><th>机型</th><th>组网 IP</th><th>延迟</th><th style="width:150px">网络共享</th></tr></thead>
      <tbody id="peers"><tr><td colspan="7" class="muted">正在查找…</td></tr></tbody>
    </table>
    <div class="muted" style="margin-top:10px;font-size:12.5px;line-height:1.7">
      每台设备可单独设置：<b>借它上网</b>＝允许对方把网络给你用；<b>共享给它</b>＝允许对方走你的网络出口。
      两个方向独立授权，随时可关。任一设备被授权后，本机自动在本机端口+1 上开共享代理
      （SOCKS5 与 HTTP CONNECT 同端口），对方把代理指向「本机 IP:该端口」即可上网。
    </div>
  </div>

  <div class="card">
    <h2>传文件 <span class="n">拖进来即可发送，也可点下面下载对方文件</span></h2>
    <div class="row" style="margin-bottom:12px">
      <span class="muted">目标：</span>
      <select id="target" style="background:#0b1220;color:var(--text);border:1px solid var(--line);border-radius:8px;padding:8px 12px;font-size:14px"></select>
    </div>
    <div class="row" style="margin-bottom:12px">
      <span class="muted">限速：</span>
      <select id="throttle" style="background:#0b1220;color:var(--text);border:1px solid var(--line);border-radius:8px;padding:8px 12px;font-size:14px">
        <option value="0">不限速</option>
        <option value="8388608">8 MB/s</option>
        <option value="4194304">4 MB/s</option>
        <option value="2097152">2 MB/s</option>
        <option value="1048576">1 MB/s</option>
        <option value="524288">512 KB/s</option>
        <option value="262144">256 KB/s</option>
      </select>
      <span class="muted" style="margin-left:8px">限制本机传输带宽，避免占满 WiFi</span>
    </div>
    <div id="drop">
      把文件<b>拖到这里</b>，或点击选择（支持多选）
      <input type="file" id="file" multiple hidden>
    </div>
    <div class="bar"><i id="prog"></i></div>
    <div class="muted" id="prog-txt" style="margin-top:6px">空闲</div>
  </div>

  <div class="card">
    <h2>本机共享目录 <span class="n" id="files-count"></span>
      <button class="btn ghost" id="btn-files" style="margin-left:auto;padding:6px 14px;font-size:13px">刷新</button>
    </h2>
    <table>
      <thead><tr><th>文件名</th><th style="width:110px">大小</th><th style="width:180px">修改时间</th><th style="width:150px">操作</th></tr></thead>
      <tbody id="files"><tr><td colspan="4" class="muted">加载中…</td></tr></tbody>
    </table>
  </div>

  <div class="card">
    <h2>日志</h2>
    <div id="log"></div>
  </div>

</div>

<script>
(function(){
  "use strict";
  var el = function(id){ return document.getElementById(id); };

  function log(msg, cls){
    var box = el("log");
    var line = document.createElement("div");
    if (cls) line.className = cls;
    var t = new Date();
    var pad = function(n){ return n < 10 ? "0" + n : "" + n; };
    line.textContent = "[" + pad(t.getHours()) + ":" + pad(t.getMinutes()) + ":" + pad(t.getSeconds()) + "] " + msg;
    box.appendChild(line);
    box.scrollTop = box.scrollHeight;
    while (box.childNodes.length > 400) box.removeChild(box.firstChild);
  }

  function sizeLabel(n){
    if (n < 1024) return n + " B";
    var u = ["KB","MB","GB","TB"], i = -1;
    do { n /= 1024; i++; } while (n >= 1024 && i < u.length - 1);
    return n.toFixed(n >= 10 ? 0 : 1) + " " + u[i];
  }

  // 用 Unicode 码点构造，避免工具链对引号实体做二次解析。
  var Q = String.fromCharCode(34);
  function esc(s){
    return String(s).replace(/[&<>"']/g, function(c){
      if (c === "&") return "&" + "amp;";
      if (c === "<") return "&" + "lt;";
      if (c === ">") return "&" + "gt;";
      if (c === Q) return "&" + "quot;";
      return "&#39;";
    });
  }

  var peers = [];
  // shareMap：peerId → 该设备的共享策略（v1.6.0），与 /api/share 同步。
  var shareMap = {};

  function loadShare(){
    return fetch("/api/share").then(function(r){ return r.json(); }).then(function(d){
      if (!d || !d.ok) return;
      var m = {};
      (d.peers || []).forEach(function(p){ m[p.peerId] = p; });
      shareMap = m;
      renderShareStatus(d);
    }).catch(function(){});
  }

  // renderShareStatus 渲染网络共享代理运行态（v1.7.0）。
  //
  // 控制台要让人一眼看清：代理开没开、端口几号、有几个人在借、拒绝过几次。
  function renderShareStatus(d){
    var box = el("share-status");
    if (!box) return;
    var px = d.proxy || {};
    var on = px.running === true;
    var port = px.port || 0;
    var active = px.active || 0;
    var total = px.total || 0;
    var rejected = px.rejected || 0;
    function fmt(n){
      n = n || 0;
      if (n < 1024) return n + " B";
      if (n < 1048576) return (n/1024).toFixed(1) + " KB";
      if (n < 1073741824) return (n/1048576).toFixed(1) + " MB";
      return (n/1073741824).toFixed(2) + " GB";
    }
    var parts = [];
    parts.push('<span class="dot ' + (on ? "on" : "off") + '"></span> ');
    if (on){
      parts.push('共享代理 <code>0.0.0.0:' + port + '</code>');
      parts.push('<span class="muted">· 并发 ' + active + ' · 累计 ' + total +
        ' · 上行 ' + fmt(px.bytesUp) + ' · 下行 ' + fmt(px.bytesDown) + '</span>');
      if (rejected > 0) parts.push('<span style="color:#f59e0b">· 已拒绝 ' + rejected + '</span>');
    } else {
      parts.push('<span class="muted">共享代理未运行（勾选下方「共享给它」后自动开启）</span>');
    }
    if (px.lastError) parts.push('<span class="muted">· 最近异常：' + esc(px.lastError) + '</span>');
    box.innerHTML = parts.join("");
  }

  function loadMe(){
    fetch("/api/info").then(function(r){ return r.json(); }).then(function(d){
      el("me-name").textContent = d.name || "—";
      el("me-ips").innerHTML = (d.ips && d.ips.length)
        ? d.ips.map(function(ip){ return "<code>" + esc(ip) + "</code>"; }).join(" ")
        : '<span class="muted">未获取到</span>';
      el("me-port").textContent = d.port || "—";
      el("me-mesh").textContent = d.meshIp || "—";
      el("hdr").textContent = (d.platform || "") + " · v" + (d.version || "?") + " · 已运行 " + (d.uptime || 0) + "s";
    }).catch(function(e){ log("读取本机信息失败：" + e, "err"); });
  }

  function loadPeers(){
    fetch("/api/peers").then(function(r){ return r.json(); }).then(function(d){
      peers = d.peers || [];
      var tb = el("peers");
      if (!peers.length){
        tb.innerHTML = '<tr><td colspan="6" class="muted">暂未发现设备。确认手机已打开 App 且在同一 WiFi，然后点「重新查找」。</td></tr>';
      } else {
        tb.innerHTML = peers.map(function(p, i){
          var pol = shareMap[p.id] || {};
          var toMe = pol.allowShareToMe === true;
          var meTo = pol.allowMeShareTo === true;
          return "<tr>"
            + '<td><span class="dot ' + (p.online ? "on" : "off") + '"></span></td>'
            + "<td>" + esc(p.name || "未知") + "</td>"
            + "<td><code>" + esc(p.ip || "—") + ":" + esc(p.port || "") + "</code></td>"
            + "<td>" + esc(p.model || p.platform || "—") + "</td>"
            + "<td><code>" + esc(p.meshIp || "—") + "</code></td>"
            + "<td>" + (p.rtt ? p.rtt + " ms" : "—") + "</td>"
            + '<td style="white-space:nowrap">'
            + '<label title="允许对方把网络给你用" style="margin-right:10px;cursor:pointer;font-size:12.5px">'
            + '<input type="checkbox" data-share="toMe" data-peer="' + esc(p.id) + '"'
            + (toMe ? " checked" : "") + (p.online ? "" : " disabled") + '> 借它上网</label>'
            + '<label title="允许对方走你的网络出口" style="cursor:pointer;font-size:12.5px">'
            + '<input type="checkbox" data-share="meTo" data-peer="' + esc(p.id) + '"'
            + (meTo ? " checked" : "") + (p.online ? "" : " disabled") + '> 共享给它</label>'
            + "</td>"
            + "</tr>";
        }).join("");
      }
      el("peer-count").textContent = peers.length ? peers.filter(function(p){ return p.online; }).length + " / " + peers.length + " 在线" : "";
      var sel = el("target"), old = sel.value;
      sel.innerHTML = peers.length
        ? peers.map(function(p, i){
            return '<option value="' + i + '"' + (p.online ? "" : " disabled") + ">"
              + esc(p.name || "未知") + " · " + esc(p.ip || "") + (p.online ? "" : "（离线）")
              + "</option>";
          }).join("")
        : '<option value="">（暂无设备）</option>';
      if (old && sel.querySelector('option[value="' + old + '"]')) sel.value = old;
    }).catch(function(e){ log("读取设备列表失败：" + e, "err"); });
  }

  function loadFiles(){
    fetch("/api/files").then(function(r){ return r.json(); }).then(function(d){
      var fs = d.files || [];
      var tb = el("files");
      el("files-count").textContent = fs.length ? fs.length + " 个文件" : "";
      if (!fs.length){
        tb.innerHTML = '<tr><td colspan="4" class="muted">共享目录还是空的。</td></tr>';
        return;
      }
      tb.innerHTML = fs.map(function(f){
        var when = new Date(f.modified);
        return "<tr><td>" + esc(f.name) + "</td>"
          + "<td>" + sizeLabel(f.size) + "</td>"
          + "<td class=\"muted\">" + when.toLocaleString() + "</td>"
          + '<td><a class="btn ghost" style="padding:5px 12px;font-size:13px;text-decoration:none;display:inline-block" '
          + 'href="/api/download?name=' + encodeURIComponent(f.name) + '">下载</a></td></tr>';
      }).join("");
    }).catch(function(e){ log("读取文件列表失败：" + e, "err"); });
  }

  // 串行上传队列：一次传一个，避免把小水管挤死。
  var queue = [], busy = false, okCount = 0, badCount = 0, totalCount = 0;

  function enqueue(files){
    for (var i = 0; i < files.length; i++) queue.push(files[i]);
    if (queue.length && totalCount === 0){
      okCount = 0; badCount = 0;
      totalCount = queue.length;
      log("加入队列 " + queue.length + " 个文件，开始传输", "ok");
    } else if (queue.length){
      totalCount += queue.length;
    }
    pump();
  }

  function pump(){
    if (busy) return;
    var f = queue.shift();
    if (!f){
      el("prog-txt").textContent = "空闲";
      el("prog").style.width = "0";
      if (totalCount){
        log("队列结束：成功 " + okCount + "，失败 " + badCount + "（共 " + totalCount + "）",
            badCount ? "warn" : "ok");
        totalCount = 0;
      }
      return;
    }
    var idx = el("target").value;
    if (idx === "" || !peers[idx]){
      log("请先选择一台在线设备", "warn");
      queue.length = 0;
      totalCount = 0;
      return;
    }
    var p = peers[idx];
    if (!p.online){ log("目标设备离线：" + p.name, "err"); badCount++; pump(); return; }
    busy = true;
    el("prog-txt").textContent = "正在发送 " + f.name + "（" + sizeLabel(f.size) + "）→ " + (p.name || p.ip);
    uploadOne(p, f, function(okFlag){
      if (okFlag === false) badCount++; else okCount++;
      busy = false;
      pump();
    });
  }

  // sendChunk 发送从 offset 开始的分片；x-qtlink-total 让服务端知道总长，未收满只保留 .part。
  function sendChunk(p, f, offset, attempt, done){
    var url = "http://" + p.ip + ":" + p.port + "/api/upload?offset=" + offset + "&name=" + encodeURIComponent(f.name);
    var blob = offset > 0 ? f.slice(offset) : f;
    var xhr = new XMLHttpRequest();
    xhr.open("POST", url, true);
    xhr.setRequestHeader("Content-Type", "application/octet-stream");
    xhr.setRequestHeader("x-qtlink-total", String(f.size));
    xhr.upload.onprogress = function(e){
      if (e.lengthComputable){
        var done0 = offset + e.loaded;
        var pct = f.size ? Math.min(100, Math.round(done0 / f.size * 100)) : 0;
        el("prog").style.width = pct + "%";
        el("prog-txt").textContent = f.name + " · " + pct + "%（" + sizeLabel(done0) + " / " + sizeLabel(f.size) + "）"
          + (offset > 0 ? " · 续传" : "");
      }
    };
    xhr.onload = function(){
      if (xhr.status === 200){
        var r = {};
        try { r = JSON.parse(xhr.responseText); } catch(e) {}
        if (r.partial){
          // 服务端只收了一部分（连接中断/大小不符），查真实偏移后立即续传。
          log("分片中断，查询已收进度后继续…", "warn");
          queryStatus(p, f.name, function(have){
            if (have <= offset){
              if (attempt >= 3){
                log("续传失败 " + f.name + "：进度未推进", "err");
                done(false);
                return;
              }
              setTimeout(function(){ sendChunk(p, f, offset, attempt + 1, done); }, 800 * (attempt + 1));
              return;
            }
            sendChunk(p, f, have, 0, done);
          }, function(){ done(false); });
          return;
        }
        log("已发送 " + f.name + "（" + sizeLabel(r.size || f.size) + "）→ " + (p.name || p.ip), "ok");
        el("prog").style.width = "100%";
        loadFiles();
        done(true);
      } else if (xhr.status === 409){
        log("服务端进度超前，重新查询后重发 " + f.name, "warn");
        queryStatus(p, f.name, function(have){ sendChunk(p, f, have, attempt + 1, done); }, function(){ done(false); });
      } else {
        log("发送失败 " + f.name + "：HTTP " + xhr.status + " " + xhr.responseText, "err");
        done(false);
      }
    };
    xhr.onerror = function(){
      log("发送中断 " + f.name + "：网络错误，重试续传（" + (attempt + 1) + "/3）", "warn");
      if (attempt >= 3){
        log("放弃 " + f.name + "：多次重试仍失败", "err");
        done(false);
        return;
      }
      setTimeout(function(){
        queryStatus(p, f.name, function(have){ sendChunk(p, f, have, attempt + 1, done); },
          function(){ sendChunk(p, f, offset, attempt + 1, done); });
      }, 800 * (attempt + 1));
    };
    xhr.send(blob);
  }

  // queryStatus 问对端「这个文件已收到多少字节」，用于断点续传。
  function queryStatus(p, name, ok, fail){
    var url = "http://" + p.ip + ":" + p.port + "/api/upload-status?name=" + encodeURIComponent(name);
    fetch(url).then(function(r){ return r.json(); }).then(function(d){
      if (d && d.finalized){ ok(-1); return; }   // -1 表示已完整存在
      ok((d && d.size) || 0);
    }).catch(function(){ fail(); });
  }

  // uploadOne 带续传的文件发送入口。
  function uploadOne(p, f, done){
    el("prog-txt").textContent = "正在检查 " + f.name + " 的传输进度…";
    queryStatus(p, f.name, function(have){
      if (have === -1){
        log("对端已有同名完整文件，跳过：" + f.name, "ok");
        el("prog").style.width = "100%";
        done(true);
        return;
      }
      if (have > 0) log(f.name + " 已有 " + sizeLabel(have) + "，从断点续传", "warn");
      sendChunk(p, f, have, 0, done);
    }, function(){
      sendChunk(p, f, 0, 0, done);
    });
  }

  // 拖拽
  var drop = el("drop");
  drop.addEventListener("click", function(){ el("file").click(); });
  el("file").addEventListener("change", function(e){
    if (e.target.files && e.target.files.length) enqueue(e.target.files);
    e.target.value = "";
  });
  ["dragenter","dragover"].forEach(function(ev){
    drop.addEventListener(ev, function(e){ e.preventDefault(); drop.classList.add("hot"); });
  });
  ["dragleave","drop"].forEach(function(ev){
    drop.addEventListener(ev, function(e){ e.preventDefault(); drop.classList.remove("hot"); });
  });
  drop.addEventListener("drop", function(e){
    if (e.dataTransfer && e.dataTransfer.files.length) enqueue(e.dataTransfer.files);
  });
  // 整个页面也接受拖拽，防止浏览器直接打开文件
  window.addEventListener("dragover", function(e){ e.preventDefault(); });
  window.addEventListener("drop", function(e){ e.preventDefault(); });

  el("btn-scan").addEventListener("click", function(){
    log("正在重新查找附近设备…");
    fetch("/api/scan", {method:"POST"}).then(function(){ loadPeers(); }).catch(function(){ loadPeers(); });
    setTimeout(loadPeers, 1500);
    setTimeout(loadPeers, 3500);
  });
  el("btn-files").addEventListener("click", loadFiles);
  el("btn-open").addEventListener("click", function(){
    fetch("/api/open-shared", {method:"POST"}).catch(function(){});
  });

  function loadThrottle(){
    fetch("/api/throttle").then(function(r){ return r.json(); }).then(function(d){
      if (!d || !d.ok) return;
      var sel = el("throttle");
      sel.value = String(d.bytesPerSecond || 0);
      if (sel.value === "") sel.value = "0";
    }).catch(function(){});
  }

  loadMe(); loadFiles(); loadThrottle();
  // 先拉共享策略再渲染设备表，避免开关首帧显示为「全关」误导用户。
  loadShare().then(loadPeers);

  // 设备表格里的共享开关：事件委托（表格每次重绘，不能在节点上直接绑）。
  el("peers").addEventListener("change", function(ev){
    var t = ev.target;
    if (!t || t.tagName !== "INPUT" || !t.getAttribute("data-share")) return;
    var pid = t.getAttribute("data-peer") || "";
    var which = t.getAttribute("data-share");
    var on = t.checked === true;
    var body = { action: "set", peerId: pid };
    var pname = "";
    for (var i = 0; i < peers.length; i++){
      if (peers[i].id === pid){ pname = peers[i].name || ""; break; }
    }
    body.peerName = pname;
    if (which === "toMe") body.allowShareToMe = on;
    else body.allowMeShareTo = on;
    if (which === "meTo" && on && pname){
      if (!confirm("允许「" + pname + "」通过组网使用本机网络上网？它的流量会消耗你的带宽。")){
        t.checked = false;
        return;
      }
    }
    fetch("/api/share", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(body)
    }).then(function(r){ return r.json(); }).then(function(d){
      if (d && d.ok){
        log((which === "toMe" ? "借它上网" : "共享给它") + "：" + (pname || pid) + " → " + (on ? "开" : "关"));
        loadShare();
      } else {
        log("设置共享策略失败", "err");
        t.checked = !on;
      }
    }).catch(function(e){ log("设置共享策略失败：" + e, "err"); t.checked = !on; });
  });
  // 限速选择：变更即写回本机配置，后续传输立即按新速率走。
  el("throttle").addEventListener("change", function(){
    var bps = parseInt(this.value, 10) || 0;
    fetch("/api/throttle?bps=" + bps, {method:"POST"}).then(function(r){ return r.json(); }).then(function(d){
      if (d && d.ok){ log("限速已设为 " + (bps > 0 ? bps + " B/s" : "不限速")); }
      else { log("设置限速失败", "err"); }
    }).catch(function(e){ log("设置限速失败：" + e, "err"); });
  });
  setInterval(function(){ loadShare().then(loadPeers); }, 5000);
  setInterval(loadFiles, 15000);
})();
</script>
</body>
</html>''';
