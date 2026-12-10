// Ponte com o Stockfish 19 (WebAssembly, roda no próprio celular).
export class Engine {
  constructor(url, onStatus) {
    this.onStatus = onStatus || (() => {});
    this.ready = false;
    this.busy = false;
    this.queue = null;
    this.job = null;
    try {
      this.w = new Worker(url);
    } catch (e) {
      this.onStatus('erro', 'Não consegui iniciar o motor: ' + e.message);
      return;
    }
    this.w.onerror = (e) => this.onStatus('erro', 'O motor falhou ao carregar (' + (e.message || 'erro') + ').');
    this.w.onmessage = (e) => this.line(String(e.data));
    this.send('uci');
  }
  send(cmd) { this.w && this.w.postMessage(cmd); }
  line(l) {
    if (l === 'uciok') {
      this.send('setoption name MultiPV value 3');
      this.send('setoption name Hash value 64');
      this.send('isready');
      return;
    }
    if (l === 'readyok') {
      if (!this.ready) { this.ready = true; this.onStatus('pronto'); }
      if (this.queue) { const q = this.queue; this.queue = null; this.start(q); }
      return;
    }
    if (!this.job) return;
    if (l.startsWith('info') && l.includes(' pv ')) {
      const g = (re) => { const m = l.match(re); return m ? m[1] : null; };
      const mpv = +(g(/ multipv (\d+)/) || 1);
      const depth = +g(/ depth (\d+)/);
      const mate = g(/ score mate (-?\d+)/);
      const cp = g(/ score cp (-?\d+)/);
      const bound = / (lowerbound|upperbound)/.test(l);
      const pv = l.split(' pv ')[1].trim().split(/\s+/);
      if (bound) return;
      this.job.lines[mpv - 1] = { depth, mate: mate !== null ? +mate : null, cp: cp !== null ? +cp : null, pv };
      this.job.onInfo && this.job.onInfo(this.job.lines.filter(Boolean), depth);
    } else if (l.startsWith('bestmove')) {
      const job = this.job; this.job = null; this.busy = false;
      const bm = l.split(/\s+/)[1];
      if (!job.cancelled) job.onDone && job.onDone(bm, job.lines.filter(Boolean));
      if (this.queue) { const q = this.queue; this.queue = null; this.start(q); }
    }
  }
  analyze(fen, ms, onInfo, onDone) {
    const req = { fen, ms, onInfo, onDone };
    if (!this.ready) { this.queue = req; return; }
    if (this.busy) { this.job.cancelled = true; this.queue = req; this.send('stop'); return; }
    this.start(req);
  }
  start(req) {
    this.busy = true;
    this.job = { ...req, lines: [] };
    this.send('position fen ' + req.fen);
    this.send('go movetime ' + req.ms);
  }
  stop() { if (this.busy) { this.job.cancelled = true; this.send('stop'); } this.queue = null; }
}
