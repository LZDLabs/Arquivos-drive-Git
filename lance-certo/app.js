import { Chess } from './chess.js';
import { PIECE_SVG } from './pieces.js';
import { Engine } from './engine.js';
import * as V from './vision.js';

{
const $ = (id) => document.getElementById(id);
const IMG = {};
for (const k in PIECE_SVG) IMG[k] = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(PIECE_SVG[k]);
const PT = { K: 'R', Q: 'D', R: 'T', B: 'B', N: 'C' };
const NAME = { K: 'Rei', Q: 'Dama', R: 'Torre', B: 'Bispo', N: 'Cavalo', P: 'Peão' };
const TKEY = 'lanceCerto.templates.v1', PKEY = 'lanceCerto.prefs.v1';
const FILES = 'abcdefgh';

const store = {
  get(k, d) { try { const v = localStorage.getItem(k); return v ? JSON.parse(v) : d; } catch { return d; } },
  set(k, v) { try { localStorage.setItem(k, JSON.stringify(v)); } catch {} },
};

// estado: board[64] em ordem FEN (0 = a8 … 63 = h1), valores 'wK', 'bP', ''
const S = {
  board: Array(64).fill(''), user: 'w', turn: 'w', power: 3000,
  mode: 'play', sel: null, targets: [], pal: 'wP', hist: [],
  scan: null, doubts: new Set(), best: null, lines: [], last: null,
  templates: store.get(TKEY, []), loaded: false,
};
S.power = store.get(PKEY, {}).power || 3000;

const idx = (file, rank) => (7 - rank) * 8 + file;
const fr = (i) => ({ file: i % 8, rank: 7 - Math.floor(i / 8) });
const sqName = (i) => { const { file, rank } = fr(i); return FILES[file] + (rank + 1); };
const nameIdx = (n) => idx(FILES.indexOf(n[0]), +n[1] - 1);
const ptSan = (san) => san.replace(/[KQRBN]/g, (c) => PT[c]);
const other = (c) => (c === 'w' ? 'b' : 'w');

// ---------- motor ----------
const engine = new Engine('stockfish-19-lite-single.js', (st, msg) => {
  $('dot').className = 'dot ' + (st === 'pronto' ? 'ok' : st === 'erro' ? 'err' : '');
  $('est').textContent = st === 'pronto' ? 'Stockfish 19 pronto no seu aparelho' : msg || st;
});

// ---------- posição <-> FEN ----------
function fen() {
  let rows = [];
  for (let r = 0; r < 8; r++) {
    let s = '', e = 0;
    for (let c = 0; c < 8; c++) {
      const p = S.board[r * 8 + c];
      if (!p) { e++; continue; }
      if (e) { s += e; e = 0; }
      s += p[0] === 'w' ? p[1] : p[1].toLowerCase();
    }
    rows.push(s + (e || ''));
  }
  const b = S.board, at = (n) => b[nameIdx(n)];
  let cr = '';
  if (at('e1') === 'wK') { if (at('h1') === 'wR') cr += 'K'; if (at('a1') === 'wR') cr += 'Q'; }
  if (at('e8') === 'bK') { if (at('h8') === 'bR') cr += 'k'; if (at('a8') === 'bR') cr += 'q'; }
  return rows.join('/') + ' ' + S.turn + ' ' + (cr || '-') + ' - 0 1';
}
function loadFen(f) {
  const ch = new Chess(f);
  S.board = Array(64).fill('');
  ch.board().forEach((row, r) => row.forEach((p, c) => { if (p) S.board[r * 8 + c] = p.color + p.type.toUpperCase(); }));
  S.turn = ch.turn();
}
function check() {
  const cnt = (p) => S.board.filter((x) => x === p).length;
  if (cnt('wK') !== 1 || cnt('bK') !== 1) return 'Preciso de exatamente um rei de cada cor. Toque em “Corrigir peças”.';
  for (let c = 0; c < 8; c++) if (S.board[c] === 'wP' || S.board[c] === 'bP' || S.board[56 + c] === 'wP' || S.board[56 + c] === 'bP') return 'Há um peão na primeira/última fileira. Corrija as peças.';
  let ch;
  try { ch = new Chess(fen()); } catch (e) { return 'Posição inválida: ' + e.message; }
  const k = S.board.indexOf(other(S.turn) + 'K');
  if (ch.isAttacked(sqName(k), S.turn)) return 'O rei de quem não joga está em xeque — talvez a vez esteja trocada.';
  return null;
}

// ---------- tabuleiro ----------
function dispToIdx(dr, dc) { return S.user === 'w' ? dr * 8 + dc : (7 - dr) * 8 + (7 - dc); }
function render() {
  const el = $('board');
  [...el.querySelectorAll('.sq,svg')].forEach((n) => n.remove());
  const frag = document.createDocumentFragment();
  for (let dr = 0; dr < 8; dr++) for (let dc = 0; dc < 8; dc++) {
    const i = dispToIdx(dr, dc), { file, rank } = fr(i);
    const d = document.createElement('div');
    d.className = 'sq' + ((file + rank) % 2 === 0 ? ' d' : '');
    if (S.last && (S.last[0] === i || S.last[1] === i)) d.classList.add('hl');
    if (S.sel === i) d.classList.add('sel');
    if (S.targets.includes(i)) d.classList.add('tg');
    if (S.doubts.has(i)) d.classList.add('doubt');
    d.dataset.i = i;
    if (dc === 0) d.insertAdjacentHTML('beforeend', `<span class="c r">${rank + 1}</span>`);
    if (dr === 7) d.insertAdjacentHTML('beforeend', `<span class="c f">${FILES[file]}</span>`);
    const p = S.board[i];
    if (p && IMG[p]) { const im = new Image(); im.src = IMG[p]; im.alt = ''; d.appendChild(im); }
    frag.appendChild(d);
  }
  el.appendChild(frag);
  if (S.best) el.insertAdjacentHTML('beforeend', arrow(S.best.slice(0, 2), S.best.slice(2, 4)));
}
function center(n) {
  const i = nameIdx(n), { file, rank } = fr(i);
  return S.user === 'w' ? [file + 0.5, 7 - rank + 0.5] : [7 - file + 0.5, rank + 0.5];
}
function arrow(a, b) {
  const [x1, y1] = center(a), [x2, y2] = center(b);
  const dx = x2 - x1, dy = y2 - y1, L = Math.hypot(dx, dy), ux = dx / L, uy = dy / L;
  const ex = x2 - ux * 0.32, ey = y2 - uy * 0.32, px = -uy, py = ux;
  const hx = x2 - ux * 0.05, hy = y2 - uy * 0.05;
  return `<svg viewBox="0 0 8 8"><line x1="${x1}" y1="${y1}" x2="${ex}" y2="${ey}" stroke="#2f7bff" stroke-width=".2" stroke-linecap="round" opacity=".92"/>
  <polygon points="${hx},${hy} ${ex + px * 0.26},${ey + py * 0.26} ${ex - px * 0.26},${ey - py * 0.26}" fill="#2f7bff" opacity=".92"/>
  <circle cx="${x1}" cy="${y1}" r=".14" fill="#2f7bff" opacity=".92"/></svg>`;
}

// ---------- análise ----------
function setSeg(id, v) { $(id).querySelectorAll('button').forEach((b) => b.classList.toggle('on', b.dataset.v === String(v))); }
function syncUI() {
  setSeg('segColor', S.user); setSeg('segTurn', S.turn === S.user ? 'me' : 'bot'); setSeg('segPow', S.power);
  $('edit').textContent = S.mode === 'edit' ? 'Pronto, analisar' : 'Corrigir peças';
  $('pal').classList.toggle('on', S.mode === 'edit');
  const n = S.templates.length;
  $('tinfo').textContent = n ? `${n} modelos de peças salvos neste aparelho.` : 'Nenhum estilo aprendido ainda.';
  $('undo').disabled = !S.hist.length;
}
function say(t, cls = '') { const m = $('msg'); m.className = 'msg ' + cls; m.textContent = t; }
function evalText(l) {
  if (!l) return '';
  const sgn = S.turn === S.user ? 1 : -1;
  if (l.mate !== null) return (l.mate * sgn > 0 ? 'Mate em ' : 'Leva mate em ') + Math.abs(l.mate);
  const v = (l.cp * sgn) / 100;
  return (v > 0 ? '+' : '') + v.toFixed(1).replace('.', ',');
}
function evalBar(l) {
  let share = 50;
  if (l) {
    const sgn = S.turn === S.user ? 1 : -1;
    share = l.mate !== null ? (l.mate * sgn > 0 ? 100 : 0) : 100 / (1 + Math.exp((-l.cp * sgn) / 250));
  }
  // barra mostra a vantagem de quem está embaixo (você)
  const bar = $('evbar');
  bar.style.height = share + '%';
  bar.style.background = S.user === 'w' ? '#f4f4f0' : '#2b2b2b';
  bar.parentElement.style.background = S.user === 'w' ? '#2b2b2b' : '#f4f4f0';
}
function pvSan(f, pv, n = 8) {
  const ch = new Chess(f), out = [];
  for (const u of pv.slice(0, n)) {
    try { const m = ch.move({ from: u.slice(0, 2), to: u.slice(2, 4), promotion: u[4] || 'q' }); out.push(ptSan(m.san)); } catch { break; }
  }
  return out;
}
function describe(f, u) {
  const ch = new Chess(f);
  const m = ch.move({ from: u.slice(0, 2), to: u.slice(2, 4), promotion: u[4] || 'q' });
  let t = `${NAME[m.piece.toUpperCase()]} de ${m.from} para ${m.to}`;
  if (m.isKingsideCastle()) t = 'Roque pequeno (rei de ' + m.from + ' para ' + m.to + ')';
  if (m.isQueensideCastle()) t = 'Roque grande (rei de ' + m.from + ' para ' + m.to + ')';
  if (m.captured) t += `, capturando ${NAME[m.captured.toUpperCase()].toLowerCase()}`;
  if (m.promotion) t += `, promovendo a ${NAME[m.promotion.toUpperCase()].toLowerCase()}`;
  if (ch.isCheckmate()) t += ' — XEQUE-MATE!';
  else if (ch.inCheck()) t += ' (xeque)';
  return { san: ptSan(m.san), text: t };
}
function analyze() {
  S.best = null; S.sel = null; S.targets = [];
  const err = check();
  render(); syncUI();
  if (err) { $('san').textContent = '—'; $('ev').textContent = ''; $('desc').textContent = err; $('lines').innerHTML = ''; $('mate').className = 'mate'; engine.stop(); return; }
  const f = fen(), ch = new Chess(f);
  if (ch.isGameOver()) {
    engine.stop();
    $('san').textContent = ch.isCheckmate() ? '#' : '½';
    $('ev').textContent = '';
    $('desc').textContent = ch.isCheckmate() ? (S.turn === S.user ? 'Você levou mate.' : 'Xeque-mate! Você venceu.') : 'Empate.';
    $('lines').innerHTML = ''; return;
  }
  const mine = S.turn === S.user;
  $('san').textContent = '…'; $('ev').textContent = '';
  $('desc').textContent = mine ? 'Calculando o melhor lance…' : 'Vez do adversário — calculando o lance provável dele…';
  $('mate').className = 'mate';
  engine.analyze(f, S.power, (lines, depth) => show(f, lines, depth, false), (bm, lines) => { show(f, lines, null, true, bm); });
}
function show(f, lines, depth, done, bm) {
  if (!lines.length && !bm) return;
  const top = lines[0];
  const u = bm && bm !== '(none)' ? bm : top && top.pv[0];
  if (!u) return;
  const mine = S.turn === S.user;
  const d = describe(f, u);
  S.best = u;
  $('san').textContent = d.san;
  $('ev').textContent = evalText(top) + (depth ? ` · prof. ${depth}` : '');
  $('desc').textContent = (mine ? '' : 'Lance provável do adversário: ') + d.text;
  const mt = $('mate');
  if (top && top.mate !== null && top.mate > 0 && mine) { mt.className = 'mate on'; mt.textContent = `Xeque-mate forçado em ${top.mate}! Siga as setas lance a lance.`; }
  else if (top && top.mate !== null && top.mate < 0 && mine) { mt.className = 'mate on'; mt.textContent = 'Cuidado: o adversário tem mate. Este é o lance que mais resiste.'; }
  else { mt.className = 'mate'; mt.textContent = ''; }
  $('lines').innerHTML = lines.slice(0, 3).map((l) => `<li><b>${esc(evalText(l))}</b><span>${esc(pvSan(f, l.pv).join(' '))}</span></li>`).join('');
  evalBar(top);
  render();
  if (done && mine) say('Faça o lance no app. Depois toque aqui o lance que o adversário respondeu (ou mande um novo print).');
}
const esc = (s) => String(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

// ---------- lances tocando no tabuleiro ----------
function pushHist() { S.hist.push({ board: S.board.slice(), turn: S.turn, last: S.last }); if (S.hist.length > 60) S.hist.shift(); }
function doMove(from, to) {
  const ch = new Chess(fen());
  let m;
  try { m = ch.move({ from: sqName(from), to: sqName(to), promotion: 'q' }); } catch { return false; }
  pushHist();
  loadFen(ch.fen());
  S.last = [from, to]; S.doubts.clear();
  return true;
}
$('board').addEventListener('click', (e) => {
  const d = e.target.closest('.sq'); if (!d) return;
  const i = +d.dataset.i;
  if (S.mode === 'edit') {
    pushHist();
    S.board[i] = S.board[i] === S.pal ? '' : S.pal;
    S.doubts.delete(i);
    learn(i);
    render(); syncUI(); return;
  }
  if (S.sel !== null && S.targets.includes(i)) {
    if (doMove(S.sel, i)) { S.sel = null; S.targets = []; afterMove(); }
    return;
  }
  const p = S.board[i];
  if (p && p[0] === S.turn && !check()) {
    const ch = new Chess(fen());
    S.sel = i; S.targets = ch.moves({ square: sqName(i), verbose: true }).map((m) => nameIdx(m.to));
  } else { S.sel = null; S.targets = []; }
  render();
});
function afterMove() {
  S.best = null;
  if (S.turn === S.user) analyze();
  else {
    render(); syncUI(); engine.stop();
    $('san').textContent = '…'; $('ev').textContent = '';
    $('desc').textContent = 'Agora toque no lance que o adversário fez (peça e destino), ou mande um novo print.';
    $('lines').innerHTML = ''; $('mate').className = 'mate';
  }
}
$('play').onclick = () => { if (S.best && doMove(nameIdx(S.best.slice(0, 2)), nameIdx(S.best.slice(2, 4)))) afterMove(); };
$('again').onclick = () => analyze();
$('undo').onclick = () => { const h = S.hist.pop(); if (!h) return; S.board = h.board; S.turn = h.turn; S.last = h.last; analyze(); };
$('startpos').onclick = () => { pushHist(); loadFen('rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1'); S.scan = null; S.last = null; S.doubts.clear(); hideDrop(); analyze(); };
$('edit').onclick = () => { S.mode = S.mode === 'edit' ? 'play' : 'edit'; S.sel = null; S.targets = []; if (S.mode === 'play') analyze(); else { render(); syncUI(); say('Escolha uma peça abaixo e toque nas casas. Tocar de novo apaga.'); } };
$('forget').onclick = () => { S.templates = []; store.set(TKEY, []); syncUI(); say('Estilo esquecido. Mande um print da posição inicial para aprender de novo.'); };

function segClick(id, fn) { $(id).addEventListener('click', (e) => { const b = e.target.closest('button'); if (b) fn(b.dataset.v); }); }
segClick('segColor', (v) => {
  if (v === S.user) return;
  if (S.scan) { S.board = S.board.slice().reverse(); S.doubts = new Set([...S.doubts].map((i) => 63 - i)); S.scan.wb = !S.scan.wb; if (S.last) S.last = S.last.map((i) => 63 - i); }
  S.turn = S.turn === S.user ? v : other(v);
  S.user = v; analyze();
});
segClick('segTurn', (v) => { S.turn = v === 'me' ? S.user : other(S.user); analyze(); });
segClick('segPow', (v) => { S.power = +v; store.set(PKEY, { power: S.power }); syncUI(); analyze(); });

// paleta de edição
const PAL = ['wK', 'wQ', 'wR', 'wB', 'wN', 'wP', '', 'bK', 'bQ', 'bR', 'bB', 'bN', 'bP'];
$('pal').innerHTML = PAL.map((p) => `<button data-p="${p}" aria-label="${p ? (p[0] === 'w' ? 'branco ' : 'preto ') + NAME[p[1]] : 'apagar'}">${p ? `<img alt="" src="${IMG[p]}">` : 'Apagar'}</button>`).join('');
$('pal').addEventListener('click', (e) => { const b = e.target.closest('button'); if (!b) return; S.pal = b.dataset.p; $('pal').querySelectorAll('button').forEach((x) => x.classList.toggle('on', x === b)); });
$('pal').querySelector('button').classList.add('on'); S.pal = 'wK';

// ---------- aprender com correções ----------
function learn(i) {
  if (!S.scan || !S.board[i]) return;
  const { file, rank } = fr(i);
  // índice na imagem
  const wb = S.scan.wb, row = wb ? 7 - rank : rank, col = wb ? file : 7 - file;
  const sq = S.scan.squares[row * 8 + col];
  if (!sq || !sq.occupied) return;
  S.templates.push({ p: S.board[i], f: Array.from(sq.feat), u: 1 });
  const per = {};
  for (let k = S.templates.length - 1; k >= 0; k--) { const t = S.templates[k]; per[t.p] = (per[t.p] || 0) + 1; if (t.u && per[t.p] > 6) S.templates.splice(k, 1); }
  store.set(TKEY, S.templates);
}

// ---------- ler print ----------
async function scanFile(file) {
  if (!file || !file.type.startsWith('image')) return;
  say('Lendo o print…');
  hideDrop();
  await new Promise((r) => setTimeout(r, 30));
  let canvas, box, squares;
  try {
    canvas = await V.fileToCanvas(file);
    box = V.findBoard(canvas);
    if (!box) { say('Não achei um tabuleiro nesse print. Tente um print da tela inteira do jogo.', 'e'); return; }
    squares = V.readSquares(canvas, box);
  } catch (e) { say('Erro ao ler a imagem: ' + e.message, 'e'); return; }
  pushHist();
  S.last = null; S.doubts.clear(); S.mode = 'play';
  if (V.looksLikeStart(squares)) {
    const wb = V.whiteAtBottomFromStart(squares);
    S.templates = V.templatesFromStart(squares, wb);
    store.set(TKEY, S.templates);
    S.scan = { squares, wb };
    S.user = wb ? 'w' : 'b';
    loadFen('rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1');
    say(`Posição inicial reconhecida e estilo das peças aprendido. Você está de ${wb ? 'brancas' : 'pretas'}.`);
    analyze(); return;
  }
  if (!S.templates.length) {
    const wb = guessFromLum(squares);
    S.scan = { squares, wb };
    S.user = wb ? 'w' : 'b';
    S.board = Array(64).fill('');
    squares.forEach((sq, k) => { if (sq.occupied) S.doubts.add(toIdx(k, wb)); });
    S.turn = S.user; S.mode = 'edit';
    render(); syncUI();
    say('Achei o tabuleiro, mas ainda não conheço o estilo das peças. Monte a posição tocando nas casas marcadas (eu aprendo com isso), ou mande um print da posição inicial de uma partida.', 'w');
    return;
  }
  const res = V.classify(squares, S.templates);
  const labels = res.map((r) => r.p);
  const wb = V.guessWhiteBottom(labels);
  S.scan = { squares, wb };
  S.user = wb ? 'w' : 'b';
  S.board = Array(64).fill('');
  res.forEach((r, k) => { const i = toIdx(k, wb); S.board[i] = r.p; if (r.p && r.conf < 0.12) S.doubts.add(i); });
  S.turn = S.user;
  const nd = S.doubts.size;
  say(`Tabuleiro lido. Você está de ${wb ? 'brancas' : 'pretas'}, vez sua.` + (nd ? ` ${nd} casa(s) com dúvida em laranja — confira.` : ''), nd ? 'w' : '');
  analyze();
}
function toIdx(k, wb) { const { file, rank } = V.imgToSquare(k, wb); return idx(file, rank); }
function guessFromLum(squares) {
  let top = 0, bot = 0;
  squares.forEach((s, k) => { if (!s.occupied) return; const v = s.fgLum > 150 ? 1 : -1; if (k < 32) top += v; else bot += v; });
  return bot >= top;
}
function hideDrop() { $('drop').classList.add('hide'); }

for (const id of ['file', 'file2']) $(id).addEventListener('change', (e) => { scanFile(e.target.files[0]); e.target.value = ''; });
document.addEventListener('paste', (e) => { const it = [...(e.clipboardData?.items || [])].find((x) => x.type.startsWith('image')); if (it) scanFile(it.getAsFile()); });
document.addEventListener('dragover', (e) => e.preventDefault());
document.addEventListener('drop', (e) => { e.preventDefault(); const f = e.dataTransfer.files[0]; if (f) scanFile(f); });
document.querySelectorAll('label.up').forEach((l) => l.addEventListener('keydown', (e) => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); l.querySelector('input').click(); } }));

loadFen('rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1');
if (S.templates.length) say('Estilo das peças já aprendido. Mande o print da sua vez de jogar.');
render(); syncUI(); evalBar(null);
window.__lc = { S, scanFile, fen };
}
