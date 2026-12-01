# -*- coding: utf-8 -*-
"""从 disk-scan.json 生成交互式容量图（WizTree 风格的 treemap）。"""
import json, os, sys, shutil

# 用法： python build_treemap.py [数据目录] [盘符]
#        不带参数 = 用当前目录里的 disk-scan.json，盘符从 JSON 里读
WS = os.path.abspath(sys.argv[1]) if len(sys.argv) > 1 else os.getcwd()
SRC = os.path.join(WS, "disk-scan.json")
OUT = os.path.join(WS, "C盘容量图.html")

G = 1024 ** 3
M = 1024 ** 2

if not os.path.exists(SRC):
    raise SystemExit("找不到 %s —— 先跑 scan_disk.py" % SRC)

_root = json.load(open(SRC, encoding="utf-8")).get("root", "C:\\")
_du = shutil.disk_usage(_root)
TOTAL = _du.total
USED = _du.used
FREE = _du.free
MIN_CHILD = 150 * M
MAX_CHILDREN = 14

data = json.load(open(SRC, encoding="utf-8"))
SCANNED = data["scanned_total"]
top_level = data["top_level"]
dir_size = data["dir_size"]
unreadable = data["unreadable"]
big_files = data["big_files"]
missing = max(USED - SCANNED, 0)


def fmt(b):
    if b >= G:
        return "%.2f GB" % (b / G)
    if b >= M:
        return "%.0f MB" % (b / M)
    return "%.0f KB" % (b / 1024)


def build():
    """把扁平的 path->size 重建成树。"""
    nodes = {}
    nodes.update(top_level)
    nodes.update(dir_size)

    children, roots = {}, []
    for p in nodes:
        parent = os.path.dirname(p)
        while parent and parent not in nodes and parent not in ("C:\\", "C:"):
            np = os.path.dirname(parent)
            if np == parent:
                break
            parent = np
        if parent in nodes and parent != p:
            children.setdefault(parent, []).append(p)
        else:
            roots.append(p)

    def make(p):
        kids = sorted(children.get(p, []), key=lambda x: -nodes[x])
        node = {"n": os.path.basename(p) or p, "s": nodes[p], "p": p}
        if kids:
            cs = [make(k) for k in kids]
            leftover = nodes[p] - sum(c["s"] for c in cs)
            if leftover > 60 * M:
                cs.append({"n": "（其余零散文件）", "s": leftover, "p": p, "rest": True})
            node["c"] = cs
        return node

    rootkids = [make(p) for p in sorted(roots, key=lambda x: -nodes[x])]
    if missing > 60 * M:
        rootkids.append({"n": "读不到的系统目录（需管理员）", "s": missing,
                         "p": "C:\\", "locked": True})
    rootkids.sort(key=lambda x: -x["s"])
    return {"n": "C: 盘", "s": USED, "p": "C:\\", "c": rootkids}


def prune(node, is_root=False):
    """砍掉过小的分支，控制节点数量。"""
    kids = node.get("c")
    if not kids:
        return node
    kids = [prune(k) for k in kids]
    keep, drop = [], 0
    for k in kids:
        if k.get("rest") or k.get("locked") or is_root or k["s"] >= MIN_CHILD:
            keep.append(k)
        else:
            drop += k["s"]
    keep.sort(key=lambda x: -x["s"])
    if len(keep) > MAX_CHILDREN and not is_root:
        drop += sum(k["s"] for k in keep[MAX_CHILDREN:])
        keep = keep[:MAX_CHILDREN]
    if drop > 40 * M:
        keep.append({"n": "（其余零散文件）", "s": drop, "p": node["p"], "rest": True})
    keep.sort(key=lambda x: -x["s"])
    node["c"] = keep
    return node


def count_nodes(n):
    return 1 + sum(count_nodes(k) for k in n.get("c", []))


tree = prune(build(), is_root=True)
print("tree nodes:", count_nodes(tree))

payload = {
    "tree": tree,
    "used": USED,
    "total": TOTAL,
    "free": FREE,
    "scanned": SCANNED,
    "missing": missing,
    "bigFiles": [{"s": s, "p": p} for s, p in big_files[:40]],
    "unreadable": unreadable,
    "generated": data["generated"],
    "stats": data["stats"],
}

HTML = """<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<title>C 盘容量图 · 178 GB 到底被谁占了</title>
<style>
  :root{ --bg:#f6f7f9; --panel:#fff; --line:#e3e6ea; --fg:#1b1f24; --sub:#5b6470; --accent:#2f6feb; }
  @media (prefers-color-scheme: dark){
    :root{ --bg:#14171c; --panel:#1c2027; --line:#2a3038; --fg:#e8ecf1; --sub:#9aa4b1; --accent:#5b9bff; }
  }
  *{box-sizing:border-box}
  body{margin:0;background:var(--bg);color:var(--fg);
       font:14px/1.6 "Microsoft YaHei UI","Microsoft YaHei",system-ui,"Segoe UI",sans-serif}
  .wrap{max-width:1300px;margin:0 auto;padding:22px 20px 60px}
  h1{font-size:22px;margin:0 0 4px}
  .meta{color:var(--sub);font-size:12.5px;margin-bottom:18px}
  .cards{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:12px;margin-bottom:16px}
  .card{background:var(--panel);border:1px solid var(--line);border-radius:10px;padding:12px 14px}
  .card .k{font-size:12px;color:var(--sub)}
  .card .v{font-size:20px;font-weight:600;margin-top:2px}
  .card.warn .v{color:#e0552b}
  .bar{height:26px;border-radius:6px;overflow:hidden;display:flex;border:1px solid var(--line);margin-bottom:8px}
  .bar div{height:100%}
  .legend{display:flex;flex-wrap:wrap;gap:10px;font-size:12px;color:var(--sub);margin-bottom:22px}
  .legend i{display:inline-block;width:10px;height:10px;border-radius:2px;margin-right:5px}
  h2{font-size:16px;margin:26px 0 10px}
  .grid{display:grid;grid-template-columns:1.4fr 1fr;gap:16px}
  @media (max-width:960px){.grid{grid-template-columns:1fr}}
  .panel{background:var(--panel);border:1px solid var(--line);border-radius:10px;padding:12px}
  #crumbs{font-size:12.5px;color:var(--sub);margin-bottom:8px;min-height:22px}
  #crumbs a{color:var(--accent);cursor:pointer;text-decoration:none}
  #crumbs a:hover{text-decoration:underline}
  svg{display:block;width:100%;height:auto;border-radius:8px;background:var(--bg)}
  .tm-label{font-size:11px;pointer-events:none;fill:#fff;font-weight:500}
  .tm-sub{font-size:10px;pointer-events:none;fill:rgba(255,255,255,.85)}
  rect.tm{cursor:pointer;stroke:var(--panel);stroke-width:1.2px}
  rect.tm:hover{opacity:.8}
  table{width:100%;border-collapse:collapse;font-size:13px}
  th,td{padding:6px 8px;border-bottom:1px solid var(--line);text-align:left;vertical-align:top}
  th{color:var(--sub);font-weight:500;font-size:12px}
  td.num{text-align:right;font-variant-numeric:tabular-nums;white-space:nowrap}
  .mini{height:7px;border-radius:4px;display:block;min-width:2px}
  .path{font-family:ui-monospace,Consolas,monospace;font-size:11.5px;color:var(--sub);word-break:break-all}
  .tag{display:inline-block;font-size:11px;padding:1px 6px;border-radius:20px;border:1px solid var(--line);color:var(--sub)}
  .note{background:var(--panel);border:1px solid var(--line);border-left:3px solid var(--accent);
        border-radius:8px;padding:12px 14px;margin-top:16px;font-size:13.5px}
  code{font-family:ui-monospace,Consolas,monospace;font-size:12.5px;background:var(--bg);padding:1px 5px;border-radius:4px}
</style>
</head>
<body>
<div class="wrap">
  <h1>C 盘容量图</h1>
  <div class="meta" id="meta"></div>
  <div class="cards" id="cards"></div>
  <div class="bar" id="topbar"></div>
  <div class="legend" id="legend"></div>

  <div class="grid">
    <div class="panel">
      <div id="crumbs"></div>
      <svg id="tm" viewBox="0 0 760 470" preserveAspectRatio="xMidYMid meet"></svg>
      <div style="font-size:12px;color:var(--sub);margin-top:8px">点方块钻进去看下一层；点上方面包屑返回。</div>
    </div>
    <div class="panel">
      <div style="font-size:13px;color:var(--sub);margin-bottom:6px" id="listTitle"></div>
      <table><tbody id="listBody"></tbody></table>
    </div>
  </div>

  <h2>最大的文件（单文件 Top 30）</h2>
  <div class="panel"><table>
    <thead><tr><th style="width:90px">体积</th><th>文件</th></tr></thead>
    <tbody id="filesBody"></tbody>
  </table></div>

  <h2>读不到的目录（普通账户无权限）</h2>
  <div class="panel"><div id="lockedBody" style="font-size:13px"></div></div>

  <div class="note" id="note"></div>
</div>
<script>
const DATA = __PAYLOAD__;
const G = 1024**3, M = 1024**2;
const PALETTE = ["#3b6fd4","#e0632f","#2f9e6b","#a24bc4","#d4a72c","#2f8fb0","#c4405a","#6f7a86","#5aa72c","#b0552f"];
let colorOf = new Map();
function colorFor(t){ if(!colorOf.has(t)) colorOf.set(t, PALETTE[colorOf.size % PALETTE.length]); return colorOf.get(t); }
function shade(hex,f){
  const n=parseInt(hex.slice(1),16); let r=(n>>16)&255,g=(n>>8)&255,b=n&255;
  r=Math.round(r*f);g=Math.round(g*f);b=Math.round(b*f);
  return "#"+((1<<24)+(r<<16)+(g<<8)+b).toString(16).slice(1);
}
function fmt(b){ if(b>=G) return (b/G).toFixed(2)+" GB"; if(b>=M) return (b/M).toFixed(0)+" MB"; return (b/1024).toFixed(0)+" KB"; }
function esc(s){ return String(s).replace(/&/g,"&amp;").replace(/</g,"&lt;"); }

document.getElementById("meta").textContent =
  "扫描 "+DATA.generated+"　·　"+DATA.stats.files.toLocaleString()+" 个文件 / "+
  DATA.stats.dirs.toLocaleString()+" 个目录　·　跳过 "+DATA.stats.skipped_links.toLocaleString()+" 个链接";

const used=DATA.used, missing=DATA.missing;
document.getElementById("cards").innerHTML = `
  <div class="card"><div class="k">C 盘总容量</div><div class="v">${fmt(DATA.total)}</div></div>
  <div class="card"><div class="k">已使用</div><div class="v">${fmt(DATA.used)}</div></div>
  <div class="card"><div class="k">可用</div><div class="v">${fmt(DATA.free)}</div></div>
  <div class="card warn"><div class="k">读不到 · 需管理员</div><div class="v">${fmt(missing)}</div></div>`;

const tops = DATA.tree.c.slice().sort((a,b)=>b.s-a.s);
document.getElementById("topbar").innerHTML = tops.map(t=>
  `<div style="width:${(t.s/used*100)}%;background:${colorFor(t.n)}" title="${esc(t.n)} ${fmt(t.s)}"></div>`).join("");
document.getElementById("legend").innerHTML = tops.map(t=>
  `<span><i style="background:${colorFor(t.n)}"></i>${esc(t.n)} <b>${fmt(t.s)}</b></span>`).join("");

function squarify(items,x,y,w,h){
  const out=[];
  const total=items.reduce((a,b)=>a+b.s,0);
  const scale=(w*h)/total;
  const nodes=items.map(it=>({it,area:it.s*scale}));
  let i=0;
  function worst(row,len){
    const s=row.reduce((a,b)=>a+b.area,0);
    const mx=Math.max(...row.map(r=>r.area)), mn=Math.min(...row.map(r=>r.area));
    return Math.max((len*len*mx)/(s*s),(s*s)/(len*len*mn));
  }
  let X=x,Y=y,W=w,H=h;
  while(i<nodes.length){
    const len=Math.max(Math.min(W,H),1);
    let row=[nodes[i]], j=i+1;
    while(j<nodes.length){
      const t=row.concat([nodes[j]]);
      if(worst(t,len)<=worst(row,len)){ row=t; j++; } else break;
    }
    const s=row.reduce((a,b)=>a+b.area,0);
    if(W>=H){
      const rw=s/Math.max(H,1);
      let yy=Y;
      row.forEach(r=>{ const rh=r.area/Math.max(rw,0.0001); out.push({...r.it,x:X,y:yy,w:rw,h:rh}); yy+=rh; });
      X+=rw; W-=rw;
    } else {
      const rh=s/Math.max(W,1);
      let xx=X;
      row.forEach(r=>{ const rw2=r.area/Math.max(rh,0.0001); out.push({...r.it,x:xx,y:Y,w:rw2,h:rh}); xx+=rw2; });
      Y+=rh; H-=rh;
    }
    i=j;
  }
  return out;
}

function attach(node,parent,top){
  node.__parent=parent;
  node.__top = top || node.n;
  (node.c||[]).forEach(c=>attach(c,node,node.__top));
}
attach(DATA.tree,null,null);

let cur=DATA.tree, stack=[];

function draw(){
  const kids=(cur.c||[]).slice().sort((a,b)=>b.s-a.s);
  const svg=document.getElementById("tm");
  if(!kids.length){ svg.innerHTML=""; return; }
  const rects=squarify(kids,0,0,760,470);
  let s="";
  rects.forEach((r,idx)=>{
    const base=colorFor(r.__top||r.n);
    const f = r.locked ? 0.0 : (r.__top===r.n ? 1 : (r.rest?0.45:0.72));
    const fill = r.locked ? "#8a939e" : shade(base,f);
    const w=Math.max(r.w-1.4,0), h=Math.max(r.h-1.4,0);
    s+=`<rect class="tm" data-i="${idx}" x="${(r.x+0.7).toFixed(1)}" y="${(r.y+0.7).toFixed(1)}" width="${w.toFixed(1)}" height="${h.toFixed(1)}" rx="3" fill="${fill}"><title>${esc(r.n)}&#10;${fmt(r.s)}</title></rect>`;
    if(r.w>80 && r.h>32){
      const label=r.n.length>17? r.n.slice(0,16)+"…" : r.n;
      s+=`<text class="tm-label" x="${(r.x+7).toFixed(1)}" y="${(r.y+17).toFixed(1)}">${esc(label)}</text>`;
      s+=`<text class="tm-sub" x="${(r.x+7).toFixed(1)}" y="${(r.y+30).toFixed(1)}">${fmt(r.s)}</text>`;
    }
  });
  svg.innerHTML=s;
  const sorted=kids;
  svg.querySelectorAll("rect.tm").forEach(el=>{
    el.addEventListener("click",()=>{
      const n=sorted[parseInt(el.dataset.i)];
      if(n && n.c && n.c.length && !n.locked){ stack.push(cur); cur=n; render(); }
    });
  });
}

function render(){
  draw();
  const path=stack.concat([cur]);
  const cr=document.getElementById("crumbs");
  cr.innerHTML=path.map((n,i)=> i===path.length-1 ? `<b>${esc(n.n)}</b>` : `<a data-i="${i}">${esc(n.n)}</a>`).join("　›　");
  cr.querySelectorAll("a").forEach(a=>a.addEventListener("click",()=>{
    const i=parseInt(a.dataset.i); cur=path[i]; stack=path.slice(0,i); render();
  }));

  const kids=(cur.c||[]).slice().sort((a,b)=>b.s-a.s);
  const total=cur.s||1;
  document.getElementById("listTitle").innerHTML = `${esc(cur.n)}　构成（共 ${fmt(cur.s)}）`;
  document.getElementById("listBody").innerHTML = kids.slice(0,24).map(k=>{
    const pct=k.s/total*100;
    return `<tr>
      <td style="width:70px"><span class="mini" style="width:${Math.max(pct*0.66,2).toFixed(0)}px;background:${k.locked?'#8a939e':colorFor(k.__top||k.n)}"></span></td>
      <td>${esc(k.n)}${k.locked?' <span class="tag">需管理员</span>':''}${k.rest?' <span class="tag">零散</span>':''}</td>
      <td class="num" style="width:78px">${fmt(k.s)}</td>
      <td class="num" style="width:52px;color:var(--sub)">${pct.toFixed(1)}%</td>
    </tr>`;
  }).join("");
}
render();

document.getElementById("filesBody").innerHTML = DATA.bigFiles.slice(0,30).map(f=>
  `<tr><td class="num">${fmt(f.s)}</td><td class="path">${esc(f.p)}</td></tr>`).join("");

const sus = DATA.unreadable.filter(p=>/WindowsApps|SystemData|Search\\\\Data|AppRepository|Diagnosis|System Volume|Recycle|PerfLogs|Windows Defender|Downloader|Models/i.test(p));
document.getElementById("lockedBody").innerHTML =
  `<div style="margin-bottom:8px">共 <b>${DATA.unreadable.length}</b> 个路径读不到，合计约 <b>${fmt(DATA.missing)}</b>（= 178 GB 已用 − 扫到的 ${fmt(DATA.scanned)}）。下面这些是最可能占地方的：</div>` +
  `<div class="path">${sus.slice(0,30).map(p=>esc(p)).join("<br>")}</div>`;

document.getElementById("note").innerHTML = __NOTE__;
</script>
</body>
</html>
"""

note = (
    "<b>怎么读这张图：</b>方块面积 = 体积；颜色 = 顶层分支（蓝=Users、橙=Windows、绿=Program Files…）。"
    "灰色块是读不到的系统目录，需要管理员权限才能测出里面是什么。<br><br>"
    "<b>为什么对不齐：</b>扫描到 " + fmt(SCANNED) + "，磁盘实际已用 " + fmt(USED) + "，差 <b>" + fmt(missing) + "</b>。"
    "主要是 <code>C:\\Program Files\\WindowsApps</code>（商店应用）、"
    "<code>C:\\ProgramData\\Microsoft\\Windows\\SystemData</code>、"
    "<code>C:\\System Volume Information</code>（还原点/卷影副本）、"
    "<code>C:\\ProgramData\\Microsoft\\Search\\Data</code>（搜索索引）—— 普通账户读不进去。<br><br>"
    "<b>要补齐这 " + fmt(missing) + "：</b>以管理员身份打开 PowerShell，跑这段，然后把结果文件告诉我：<br>"
    "<code>$p='C:\\Program Files\\WindowsApps','C:\\ProgramData\\Microsoft\\Windows\\SystemData',"
    "'C:\\System Volume Information','C:\\ProgramData\\Microsoft\\Search\\Data','C:\\PerfLogs';"
    "$p | %{ $s=(Get-ChildItem $_ -Recurse -File -Force -EA SilentlyContinue | Measure-Object Length -Sum).Sum;"
    "\"{0} = {1:N2} GB\" -f $_,($s/1GB) } | Out-File \"$env:USERPROFILE\\Desktop\\c-unlock.txt\" -Encoding UTF8</code>"
)

html_out = HTML.replace("__PAYLOAD__", json.dumps(payload, ensure_ascii=False)) \
               .replace("__NOTE__", json.dumps(note, ensure_ascii=False))

with open(OUT, "w", encoding="utf-8") as f:
    f.write(html_out)

print("written:", OUT, len(html_out), "bytes")
print("missing: %.2f GB" % (missing / G))
