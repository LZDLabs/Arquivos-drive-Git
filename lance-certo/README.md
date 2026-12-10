# Lance Certo

Assistente de xadrez para celular: envie o print do tabuleiro → o app acha o tabuleiro,
reconhece as peças, vê se você é brancas ou pretas e o Stockfish 19 (WebAssembly, roda no
aparelho) mostra o melhor lance com seta, avaliação e alerta de xeque-mate.

- Abra `index.html` por um servidor estático (ex.: `python3 -m http.server`).
- Primeiro uso: envie um print da posição inicial de uma partida para o app aprender o estilo das peças.

Use contra bots ou em análise — motor em partidas contra pessoas viola o fair play dos sites.

Créditos: Stockfish.js 19 (GPLv3, nmrugg/Chess.com), chess.js (BSD-2), peças Wikimedia Commons
(Cburnett, CC BY-SA 3.0) via cm-chessboard.
