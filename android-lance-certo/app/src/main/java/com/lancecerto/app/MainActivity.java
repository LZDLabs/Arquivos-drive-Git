package com.lancecerto.app;

import android.app.Activity;
import android.content.Intent;
import android.net.Uri;
import android.os.Bundle;
import android.webkit.ValueCallback;
import android.webkit.WebChromeClient;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;

import java.io.ByteArrayOutputStream;
import java.io.InputStream;

/**
 * Lance Certo: abre o app web (assets/www) num WebView servido por um mini servidor local,
 * para que módulos JS, Web Worker e o WebAssembly do Stockfish carreguem normalmente.
 * Também recebe prints pelo menu "Compartilhar" do Android.
 */
public class MainActivity extends Activity {
    private static final int PICK = 41;
    private WebView web;
    private LocalServer server;
    private ValueCallback<Uri[]> pickCallback;
    private boolean pageReady = false;
    private boolean pendingShare = false;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        try {
            server = new LocalServer(getAssets());
        } catch (Exception e) {
            throw new RuntimeException(e);
        }
        web = new WebView(this);
        setContentView(web);
        WebSettings s = web.getSettings();
        s.setJavaScriptEnabled(true);
        s.setDomStorageEnabled(true);
        s.setDatabaseEnabled(true);
        s.setAllowFileAccess(false);
        s.setMediaPlaybackRequiresUserGesture(true);
        web.setWebViewClient(new WebViewClient() {
            @Override
            public void onPageFinished(WebView view, String url) {
                pageReady = true;
                if (pendingShare) injectShared();
            }

            @Override
            public boolean shouldOverrideUrlLoading(WebView view, String url) {
                if (url.startsWith(server.base())) return false;
                try { startActivity(new Intent(Intent.ACTION_VIEW, Uri.parse(url))); } catch (Exception ignored) {}
                return true;
            }
        });
        web.setWebChromeClient(new WebChromeClient() {
            @Override
            public boolean onShowFileChooser(WebView v, ValueCallback<Uri[]> cb, FileChooserParams p) {
                if (pickCallback != null) pickCallback.onReceiveValue(null);
                pickCallback = cb;
                Intent i = new Intent(Intent.ACTION_GET_CONTENT);
                i.addCategory(Intent.CATEGORY_OPENABLE);
                i.setType("image/*");
                try {
                    startActivityForResult(Intent.createChooser(i, "Escolha o print"), PICK);
                } catch (Exception e) {
                    pickCallback = null;
                    return false;
                }
                return true;
            }
        });
        handleShare(getIntent());
        web.loadUrl(server.base() + "index.html");
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        handleShare(intent);
    }

    @SuppressWarnings("deprecation")
    private void handleShare(Intent intent) {
        if (intent == null || !Intent.ACTION_SEND.equals(intent.getAction())) return;
        Uri uri = intent.getParcelableExtra(Intent.EXTRA_STREAM);
        if (uri == null) return;
        try (InputStream in = getContentResolver().openInputStream(uri)) {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] buf = new byte[65536];
            int n;
            while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
            String type = intent.getType();
            server.setShared(out.toByteArray(), type != null && type.startsWith("image/") && !type.equals("image/*") ? type : "image/png");
            pendingShare = true;
            if (pageReady) injectShared();
        } catch (Exception ignored) {}
    }

    private void injectShared() {
        pendingShare = false;
        String js = "(function t(n){if(window.__lc){fetch('/__shared?'+Date.now()).then(function(r){return r.blob()})"
                + ".then(function(b){window.__lc.scanFile(new File([b],'print',{type:b.type||'image/png'}))})}"
                + "else if(n<100)setTimeout(function(){t(n+1)},150)})(0)";
        web.evaluateJavascript(js, null);
    }

    @Override
    protected void onActivityResult(int req, int res, Intent data) {
        super.onActivityResult(req, res, data);
        if (req != PICK || pickCallback == null) return;
        Uri[] result = null;
        if (res == RESULT_OK && data != null && data.getData() != null) result = new Uri[]{data.getData()};
        pickCallback.onReceiveValue(result);
        pickCallback = null;
    }

    @Override
    public void onBackPressed() {
        if (web != null && web.canGoBack()) web.goBack();
        else super.onBackPressed();
    }

    @Override
    protected void onDestroy() {
        if (server != null) server.stop();
        super.onDestroy();
    }
}
