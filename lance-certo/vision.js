// Visão computacional: acha o tabuleiro num print, lê as casas e reconhece as peças.
// Funciona com qualquer tema de tabuleiro (verde do Chess.com, madeira, azul...),
// porque aprende o estilo das peças com um print da posição inicial.

const GRID = 20;          // cada casa vira uma imagem 20x20 para comparação
const FG_DIST = 24;       // distância de cor mínima para um pixel contar como "peça"
const OCC_MIN = 0.07;     // fração mínima de pixels de peça para a casa estar ocupada

export async function fileToCanvas(file) {
  const bmp = await createImageBitmap(file);
  const c = document.createElement('canvas');
  c.width = bmp.width; c.height = bmp.height;
  const ctx = c.getContext('2d', { willReadFrequently: true });
  ctx.drawImage(bmp, 0, 0);
  bmp.close && bmp.close();
  return c;
}

function pix(data, w, x, y) { const i = ((y | 0) * w + (x | 0)) * 4; return [data[i], data[i + 1], data[i + 2]]; }
function d3(a, b) { const r = a[0] - b[0], g = a[1] - b[1], bl = a[2] - b[2]; return Math.sqrt(r * r + g * g + bl * bl); }
const lum = (c) => 0.299 * c[0] + 0.587 * c[1] + 0.114 * c[2];

// ---------- 1. Encontrar o tabuleiro ----------
function scoreBoard(data, w, x0, y0, s, pts) {
  const q = s / 8;
  let L = [0, 0, 0], D = [0, 0, 0], nL = 0, nD = 0;
  const cols = [];
  for (let r = 0; r < 8; r++) for (let c = 0; c < 8; c++) for (const [fx, fy] of pts) {
    const p = pix(data, w, x0 + (c + fx) * q, y0 + (r + fy) * q);
    const light = (r + c) % 2 === 0;
    cols.push(p, light);
    const t = light ? L : D; t[0] += p[0]; t[1] += p[1]; t[2] += p[2];
    light ? nL++ : nD++;
  }
  L = L.map((v) => v / nL); D = D.map((v) => v / nD);
  let dev = 0;
  for (let i = 0; i < cols.length; i += 2) dev += d3(cols[i], cols[i + 1] ? L : D);
  dev /= cols.length / 2;
  const sep = d3(L, D);
  if (sep < 18) return -1e9;
  return sep - 2.2 * dev + s * 0.004;
}

export function findBoard(canvas) {
  const W = canvas.width, H = canvas.height;
  const k = Math.min(1, 560 / Math.max(W, H));
  const w = Math.round(W * k), h = Math.round(H * k);
  const sc = document.createElement('canvas'); sc.width = w; sc.height = h;
  const sctx = sc.getContext('2d', { willReadFrequently: true });
  sctx.imageSmoothingQuality = 'high';
  sctx.drawImage(canvas, 0, 0, w, h);
  const data = sctx.getImageData(0, 0, w, h).data;

  const coarse = [[0.13, 0.13], [0.87, 0.87]];
  let best = { sc: -1e9 };
  const minS = Math.round(Math.min(w, h) * 0.3), maxS = Math.min(w, h);
  const step = 3;
  for (let s = maxS; s >= minS; s -= step)
    for (let y = 0; y + s <= h; y += step)
      for (let x = 0; x + s <= w; x += step) {
        const v = scoreBoard(data, w, x, y, s, coarse);
        if (v > best.sc) best = { sc: v, x, y, s };
      }
  if (best.sc < 0) return null;
  // refino fino
  const fine = [[0.1, 0.1], [0.9, 0.1], [0.1, 0.9], [0.9, 0.9]];
  let b2 = { sc: -1e9 };
  for (let s = best.s - 4; s <= best.s + 4; s++)
    for (let y = best.y - 4; y <= best.y + 4; y++)
      for (let x = best.x - 4; x <= best.x + 4; x++) {
        if (x < 0 || y < 0 || x + s > w || y + s > h) continue;
        const v = scoreBoard(data, w, x, y, s, fine);
        if (v > b2.sc) b2 = { sc: v, x, y, s };
      }
  // refino das bordas na resolução cheia: procura a borda exata do tabuleiro
  let box = { x: b2.x / k, y: b2.y / k, s: b2.s / k, score: b2.sc };
  box = refineEdges(canvas, box);
  return box;
}

function refineEdges(canvas, box) {
  const ctx = canvas.getContext('2d', { willReadFrequently: true });
  const W = canvas.width, H = canvas.height;
  const data = ctx.getImageData(0, 0, W, H).data;
  let best = { v: -1e9 };
  const all = [];
  const r = Math.max(2, Math.round(box.s / 160));
  // pontos colados nas bordas de cada casa: 1-2 px de erro já jogam a amostra na casa vizinha
  const pts = [[0.03, 0.03], [0.97, 0.03], [0.03, 0.97], [0.97, 0.97], [0.5, 0.03], [0.03, 0.5], [0.97, 0.5], [0.5, 0.97]];
  for (let ds = -2 * r; ds <= 2 * r; ds++)
    for (let dy = -2 * r; dy <= 2 * r; dy++)
      for (let dx = -2 * r; dx <= 2 * r; dx++) {
        const x = box.x + dx, y = box.y + dy, s = box.s + ds;
        if (x < 0 || y < 0 || x + s > W + 0.5 || y + s > H + 0.5) continue;
        const v = scoreBoard(data, W, x, y, s, pts);
        all.push([v, x, y, s]);
        if (v > best.v) best = { v, x, y, s };
      }
  if (best.v <= -1e9) return box;
  // centro do platô de melhores encaixes = posição mais precisa
  const top = all.filter((a) => a[0] >= best.v - 0.6);
  const m = (k) => top.reduce((t, a) => t + a[k], 0) / top.length;
  return { x: m(1), y: m(2), s: m(3), score: box.score };
}

// ---------- 2. Ler as casas ----------
export function readSquares(canvas, box) {
  const ctx = canvas.getContext('2d', { willReadFrequently: true });
  const q = box.s / 8;
  const out = [];
  for (let r = 0; r < 8; r++) for (let c = 0; c < 8; c++) {
    const x0 = Math.round(box.x + c * q), y0 = Math.round(box.y + r * q), qs = Math.max(8, Math.round(q));
    const img = ctx.getImageData(x0, y0, qs, qs);
    out.push(readSquare(img.data, qs));
  }
  return out;
}

function readSquare(data, q) {
  // cor de fundo = "medoide" dos 4 cantos (ignora a letra/número de coordenada num canto)
  const m = Math.max(2, Math.round(q * 0.06));
  const avg = (cx, cy) => {
    let a = [0, 0, 0], n = 0;
    for (let y = cy - 1; y <= cy + 1; y++) for (let x = cx - 1; x <= cx + 1; x++) { const p = pix(data, q, x, y); a[0] += p[0]; a[1] += p[1]; a[2] += p[2]; n++; }
    return a.map((v) => v / n);
  };
  const corners = [avg(m, m), avg(q - 1 - m, m), avg(m, q - 1 - m), avg(q - 1 - m, q - 1 - m)];
  let bg = corners[0], bd = 1e9;
  for (const a of corners) { const t = corners.reduce((s, b) => s + d3(a, b), 0); if (t < bd) { bd = t; bg = a; } }

  // grade GRIDxGRID: valor = luminância da peça, ou 128 onde é fundo
  const feat = new Uint8Array(GRID * GRID);
  let fgCount = 0, fgLum = 0, total = 0;
  const inset = q * 0.04, span = q - 2 * inset, cell = span / GRID;
  for (let gy = 0; gy < GRID; gy++) for (let gx = 0; gx < GRID; gx++) {
    let acc = 0, n = 0;
    for (let sy = 0; sy < 3; sy++) for (let sx = 0; sx < 3; sx++) {
      const x = inset + (gx + (sx + 0.5) / 3) * cell, y = inset + (gy + (sy + 0.5) / 3) * cell;
      const p = pix(data, q, x, y);
      const fg = d3(p, bg) > FG_DIST;
      const l = lum(p);
      acc += fg ? l : 128; n++;
      total++;
      if (fg) { fgCount++; fgLum += l; }
    }
    feat[gy * GRID + gx] = Math.round(acc / n);
  }
  const occ = fgCount / total;
  return { feat, occ, occupied: occ > OCC_MIN, fgLum: fgCount ? fgLum / fgCount : 0, bg };
}

// ---------- 3. Reconhecer peças ----------
function dist(a, b) {
  // compara com tolerância de 1 célula de deslocamento
  let best = 1e9;
  for (let oy = -1; oy <= 1; oy++) for (let ox = -1; ox <= 1; ox++) {
    let s = 0, n = 0;
    for (let y = 1; y < GRID - 1; y++) {
      const ra = y * GRID, rb = (y + oy) * GRID + ox;
      for (let x = 1; x < GRID - 1; x++) { s += Math.abs(a[ra + x] - b[rb + x]); n++; }
    }
    s /= n; if (s < best) best = s;
  }
  return best;
}

export function classify(squares, templates) {
  // devolve, por casa (ordem da imagem: linha 0 = topo), {p:'wN'|'bP'|'', conf}
  const res = squares.map((sq, i) => {
    if (!sq.occupied || !templates.length) return { p: '', conf: 1, d: {} };
    const row = Math.floor(i / 8);
    const d = {};
    for (const t of templates) { const v = dist(sq.feat, t.f); if (!(t.p in d) || v < d[t.p]) d[t.p] = v; }
    for (const p in d) if ((row === 0 || row === 7) && p[1] === 'P') d[p] += 1e6; // peão nunca na 1ª/8ª
    const ranked = Object.entries(d).sort((a, b) => a[1] - b[1]);
    const [p, v] = ranked[0];
    const v2 = ranked[1] ? ranked[1][1] : v * 2 + 10;
    return { p, conf: Math.min(1, (v2 - v) / (v + 1)), d };
  });
  // exatamente um rei de cada cor
  for (const c of 'wb') {
    const K = c + 'K';
    const ks = res.map((r, i) => i).filter((i) => res[i].p === K);
    const sameColor = res.map((r, i) => i).filter((i) => res[i].p && res[i].p[0] === c && K in res[i].d);
    if (ks.length === 0 && sameColor.length) {
      const i = sameColor.sort((a, b) => (res[a].d[K] - res[a].d[res[a].p]) - (res[b].d[K] - res[b].d[res[b].p]))[0];
      res[i].p = K; res[i].conf = 0;
    } else if (ks.length > 1) {
      ks.sort((a, b) => res[a].d[K] - res[b].d[K]);
      for (const i of ks.slice(1)) {
        const alt = Object.entries(res[i].d).filter(([p]) => p !== K && p[0] === c).sort((a, b) => a[1] - b[1])[0];
        if (alt) { res[i].p = alt[0]; res[i].conf = 0; }
      }
    }
  }
  return res;
}

// Sem modelos: pelo menos dá para separar brancas/pretas pela luminância.
export function guessColorOnly(squares) {
  return squares.map((s) => (s.occupied ? (s.fgLum > 150 ? 'w?' : 'b?') : ''));
}

// ---------- 4. Posição inicial (calibração automática) ----------
export function looksLikeStart(squares) {
  for (let i = 0; i < 64; i++) {
    const row = Math.floor(i / 8);
    const shouldOcc = row <= 1 || row >= 6;
    if (squares[i].occupied !== shouldOcc) return false;
  }
  return true;
}

const START_BACK = ['R', 'N', 'B', 'Q', 'K', 'B', 'N', 'R'];
// pieceAt(file 0-7, rank 0-7) da posição inicial
function startPiece(file, rank) {
  if (rank === 0) return 'w' + START_BACK[file];
  if (rank === 1) return 'wP';
  if (rank === 6) return 'bP';
  if (rank === 7) return 'b' + START_BACK[file];
  return '';
}

export function whiteAtBottomFromStart(squares) {
  const avg = (rows) => {
    let s = 0, n = 0;
    for (const r of rows) for (let c = 0; c < 8; c++) { s += squares[r * 8 + c].fgLum; n++; }
    return s / n;
  };
  return avg([6, 7]) > avg([0, 1]);
}

// converte índice da imagem para (file, rank) conforme a orientação
export function imgToSquare(i, whiteBottom) {
  const row = Math.floor(i / 8), col = i % 8;
  return whiteBottom ? { file: col, rank: 7 - row } : { file: 7 - col, rank: row };
}

export function templatesFromStart(squares, whiteBottom) {
  const t = [];
  squares.forEach((sq, i) => {
    const { file, rank } = imgToSquare(i, whiteBottom);
    const p = startPiece(file, rank);
    if (p) t.push({ p, f: Array.from(sq.feat) });
  });
  return t;
}

// orientação pela distribuição das peças (quem está embaixo?)
export function guessWhiteBottom(labels) {
  let ws = 0, wn = 0, bs = 0, bn = 0, wk = -1, bk = -1;
  labels.forEach((p, i) => {
    const row = Math.floor(i / 8);
    if (!p) return;
    if (p[0] === 'w') { ws += row; wn++; if (p[1] === 'K') wk = row; }
    if (p[0] === 'b') { bs += row; bn++; if (p[1] === 'K') bk = row; }
  });
  let score = (wn ? ws / wn : 3.5) - (bn ? bs / bn : 3.5);
  if (wk >= 0 && bk >= 0) score += (wk - bk) / 3.5;
  return score >= 0;
}
