package com.lancecerto.app;

import android.content.res.AssetManager;

import java.io.BufferedReader;
import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;

/** Servidor HTTP mínimo, só em 127.0.0.1, que entrega os arquivos de assets/www. */
class LocalServer {
    private final AssetManager assets;
    private final ServerSocket socket;
    private volatile boolean running = true;
    private volatile byte[] shared;
    private volatile String sharedType = "image/png";

    LocalServer(AssetManager assets) throws Exception {
        this.assets = assets;
        this.socket = new ServerSocket(0, 50, InetAddress.getByName("127.0.0.1"));
        Thread t = new Thread(this::loop, "lance-certo-http");
        t.setDaemon(true);
        t.start();
    }

    String base() { return "http://127.0.0.1:" + socket.getLocalPort() + "/"; }

    void setShared(byte[] data, String type) { shared = data; sharedType = type; }

    void stop() {
        running = false;
        try { socket.close(); } catch (Exception ignored) {}
    }

    private void loop() {
        while (running) {
            try {
                Socket c = socket.accept();
                new Thread(() -> serve(c)).start();
            } catch (Exception e) {
                if (!running) return;
            }
        }
    }

    private void serve(Socket c) {
        try (Socket s = c) {
            BufferedReader r = new BufferedReader(new InputStreamReader(s.getInputStream(), StandardCharsets.ISO_8859_1));
            String line = r.readLine();
            if (line == null) return;
            String h;
            while ((h = r.readLine()) != null && !h.isEmpty()) { /* ignora cabeçalhos */ }
            String[] parts = line.split(" ");
            String path = parts.length > 1 ? parts[1] : "/";
            int q = path.indexOf('?');
            if (q >= 0) path = path.substring(0, q);
            if (path.equals("/")) path = "/index.html";
            OutputStream out = s.getOutputStream();
            byte[] body;
            String type;
            if (path.equals("/__shared")) {
                body = shared;
                type = sharedType;
            } else if (path.contains("..")) {
                body = null;
                type = "text/plain";
            } else {
                body = readAsset("www" + path);
                type = mime(path);
            }
            if (body == null) {
                out.write("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".getBytes(StandardCharsets.ISO_8859_1));
            } else {
                String head = "HTTP/1.1 200 OK\r\nContent-Type: " + type + "\r\nContent-Length: " + body.length
                        + "\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n";
                out.write(head.getBytes(StandardCharsets.ISO_8859_1));
                if (!"HEAD".equals(parts[0])) out.write(body);
            }
            out.flush();
        } catch (Exception ignored) {}
    }

    private byte[] readAsset(String name) {
        try (InputStream in = assets.open(name)) {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] buf = new byte[65536];
            int n;
            while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
            return out.toByteArray();
        } catch (Exception e) {
            return null;
        }
    }

    private static String mime(String p) {
        if (p.endsWith(".html")) return "text/html; charset=utf-8";
        if (p.endsWith(".js")) return "text/javascript; charset=utf-8";
        if (p.endsWith(".wasm")) return "application/wasm";
        if (p.endsWith(".css")) return "text/css; charset=utf-8";
        if (p.endsWith(".svg")) return "image/svg+xml";
        if (p.endsWith(".png")) return "image/png";
        if (p.endsWith(".json")) return "application/json";
        return "application/octet-stream";
    }
}
