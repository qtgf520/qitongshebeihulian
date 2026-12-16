/// 内置 Web 预览页（设备信息 + 共享文件列表 + 上传入口）。
///
/// 纯静态 HTML/CSS/JS 字符串，不依赖任何三方资源，做到离线内网可用。
/// 对端设备用浏览器打开 `http://本机IP:端口/` 即可看到本机设备信息与文件。
String buildDevicePageHtml({
  required String deviceId,
  required String deviceName,
  required int port,
  required String platform,
  required List<String> ips,
  required String version,
  required List<Map<String, dynamic>> peers,
}) {
  final ipList = ips.isEmpty
      ? '<li class="muted">未获取到局域网地址</li>'
      : ips.map((ip) => '<li><code>$ip</code></li>').join();

  final peerRows = peers.isEmpty
      ? '<tr><td colspan="4" class="muted">暂未发现其他设备</td></tr>'
      : peers.map((p) {
          final name = _esc('${p['name'] ?? '未知'}');
          final ip = _esc('${p['ip'] ?? ''}');
          final pt = _esc('${p['port'] ?? ''}');
          final mode = _esc('${p['mode'] ?? ''}');
          return '<tr><td>$name</td><td><code>$ip</code></td><td><code>$pt</code></td><td>$mode</td></tr>';
        }).join();

  return '''
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>綦桐组网 · ${_esc(deviceName)}</title>
<style>
  :root{--primary:#4F46E5;--cyan:#06B6D4;--bg:#0F172A;--card:#1E293B;--border:#334155;--text:#E2E8F0;--muted:#94A3B8}
  *{box-sizing:border-box}
  body{margin:0;padding:18px;background:var(--bg);color:var(--text);
       font-family:-apple-system,"PingFang SC","Microsoft YaHei",system-ui,sans-serif;line-height:1.6}
  h1{font-size:20px;margin:0 0 4px}
  h2{font-size:15px;margin:22px 0 10px;color:var(--cyan);letter-spacing:.5px}
  .sub{color:var(--muted);font-size:13px;margin-bottom:16px}
  .card{background:var(--card);border:1px solid var(--border);border-radius:14px;padding:14px 16px}
  .grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(140px,1fr));gap:10px}
  .kv{background:#27344A;border-radius:10px;padding:10px 12px}
  .kv .k{font-size:12px;color:var(--muted)}
  .kv .v{font-size:15px;font-weight:600;word-break:break-all}
  code{background:#0B1220;border-radius:5px;padding:1px 6px;color:var(--cyan);font-size:13px}
  ul{margin:6px 0 0;padding-left:18px}
  li{margin:2px 0}
  table{width:100%;border-collapse:collapse;font-size:14px}
  th,td{text-align:left;padding:8px 6px;border-bottom:1px solid var(--border);vertical-align:middle}
  th{color:var(--muted);font-weight:500;font-size:12px}
  .muted{color:var(--muted)}
  .file{display:flex;align-items:center;justify-content:space-between;gap:10px;
        padding:10px 0;border-bottom:1px solid var(--border)}
  .file:last-child{border-bottom:none}
  .file .nm{font-size:14px;word-break:break-all}
  .file .sz{font-size:12px;color:var(--muted);white-space:nowrap}
  a.btn{display:inline-block;background:var(--primary);color:#fff;text-decoration:none;
        padding:7px 14px;border-radius:9px;font-size:13px}
  a.btn.ghost{background:transparent;border:1px solid var(--border);color:var(--cyan)}
  .empty{color:var(--muted);font-size:13px;padding:10px 0}
</style>
</head>
<body>
  <h1>${_esc(deviceName)}</h1>
  <div class="sub">綦桐设备端到端组网 · 版本 $version · 已运行在线</div>

  <div class="card">
    <div class="grid">
      <div class="kv"><div class="k">设备 ID</div><div class="v" style="font-size:13px">${_esc(deviceId)}</div></div>
      <div class="kv"><div class="k">HTTP 端口</div><div class="v">$port</div></div>
      <div class="kv"><div class="k">平台</div><div class="v">${_esc(platform)}</div></div>
    </div>
    <h2>本机 IP 地址</h2>
    <ul>$ipList</ul>
  </div>

  <h2>已组网设备</h2>
  <div class="card">
    <table>
      <tr><th>名称</th><th>IP</th><th>端口</th><th>链路</th></tr>
      $peerRows
    </table>
  </div>

  <h2>共享文件 <span id="cnt" class="muted"></span></h2>
  <div class="card" id="files"><div class="empty">加载中…</div></div>

  <h2>上传文件</h2>
  <div class="card">
    <input type="file" id="up" multiple>
    <div id="upmsg" class="muted" style="font-size:13px;margin-top:8px"></div>
  </div>

<script>
const el = (id) => document.getElementById(id);
const fmt = (n) => {
  const u = ['B','KB','MB','GB','TB']; let v = n, i = 0;
  while (v >= 1024 && i < u.length - 1) { v /= 1024; i++; }
  return i === 0 ? n + 'B' : v.toFixed(1) + u[i];
};
async function loadFiles() {
  try {
    const r = await fetch('/api/files');
    const j = await r.json();
    const list = j.files || [];
    el('cnt').textContent = list.length ? '(' + list.length + ')' : '';
    if (!list.length) { el('files').innerHTML = '<div class="empty">共享目录为空，可在 App 内导入文件或在此上传</div>'; return; }
    el('files').innerHTML = list.map(f =>
      '<div class="file"><div><div class="nm">' + f.name + '</div>' +
      '<div class="sz">' + fmt(f.size) + '</div></div>' +
      '<a class="btn" href="/api/download?name=' + encodeURIComponent(f.name) + '">下载</a></div>'
    ).join('');
  } catch (e) {
    el('files').innerHTML = '<div class="empty">读取失败：' + e + '</div>';
  }
}
el('up').addEventListener('change', async (ev) => {
  const files = Array.from(ev.target.files || []);
  for (const f of files) {
    el('upmsg').textContent = '上传中：' + f.name;
    try {
      const r = await fetch('/api/upload?name=' + encodeURIComponent(f.name), { method: 'POST', body: f });
      const j = await r.json();
      el('upmsg').textContent = j.ok ? ('已上传：' + j.name) : ('失败：' + (j.error || '未知'));
    } catch (e) { el('upmsg').textContent = '失败：' + e; }
  }
  loadFiles();
});
loadFiles();
setInterval(loadFiles, 15000);
</script>
</body>
</html>
''';
}

String _esc(String s) => s
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '"');
