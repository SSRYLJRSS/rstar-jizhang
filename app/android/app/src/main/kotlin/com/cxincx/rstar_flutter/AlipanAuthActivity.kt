package com.cxincx.rstar_flutter

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.util.Log
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient

/**
 * 阿里云盘网页授权页（WP-23c）。
 *
 * 在应用内 WebView 打开开放平台的 `oauth/authorize`（`redirect_uri=oob` + PKCE）：
 * 用户在网页里登录/授权后，页面 URL 或正文里会出现授权码，本页自动提取并
 * 经 [MainActivity.deliverAuth] 回传 Flutter——用户不需要复制任何码。
 *
 * 同时兼容外部 deep link 直接带 `code` 拉起（scheme `ypauth<client_id>`）的情况。
 */
class AlipanAuthActivity : Activity() {

    private var web: WebView? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // 外部 deep link 直接带 code（移动应用注册方式）
        if (handleUri(intent?.data)) return
        val url = intent?.getStringExtra(EXTRA_URL)
        if (url.isNullOrEmpty()) {
            finish()
            return
        }
        val view = WebView(this)
        web = view
        view.settings.javaScriptEnabled = true
        view.settings.domStorageEnabled = true
        view.webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(
                v: WebView,
                request: WebResourceRequest
            ): Boolean {
                Log.i(TAG, "override ${request.url}")
                return handleUri(request.url)
            }

            @Suppress("DEPRECATION")
            override fun shouldOverrideUrlLoading(v: WebView, url: String): Boolean {
                Log.i(TAG, "override(legacy) $url")
                return handleUri(Uri.parse(url))
            }

            override fun onPageFinished(v: WebView, url: String?) {
                Log.i(TAG, "pageFinished $url")
                if (url != null && handleUri(Uri.parse(url))) return
                // 兜底：oob 结果页把授权码显示在正文/输入框里时自动提取
                v.evaluateJavascript(JS_EXTRACT) { raw ->
                    val code = extractFromJs(raw)
                    Log.i(TAG, "js extract len=${code?.length ?: 0} raw=${raw?.take(40)}")
                    if (!code.isNullOrEmpty()) finishWith(code, null)
                }
            }
        }
        setContentView(view)
        view.loadUrl(url)
    }

    /** 识别 code/error；返回 true 表示已处理并结束。 */
    private fun handleUri(uri: Uri?): Boolean {
        if (uri == null) return false
        val code = uri.getQueryParameter("code")
        val error = uri.getQueryParameter("error")
            ?: uri.getQueryParameter("error_description")
        if (!code.isNullOrEmpty()) {
            finishWith(code, null)
            return true
        }
        if (!error.isNullOrEmpty()) {
            finishWith(null, error)
            return true
        }
        return false
    }

    private fun finishWith(code: String?, error: String?) {
        Log.i(TAG, "finishWith codeLen=${code?.length ?: 0} error=$error")
        getSharedPreferences(PREFS, MODE_PRIVATE).edit().apply {
            if (code != null) putString("code", code) else remove("code")
            if (error != null) putString("error", error) else remove("error")
        }.apply()
        MainActivity.deliverAuth(code, error)
        finish()
    }

    override fun onBackPressed() {
        val w = web
        if (w != null && w.canGoBack()) {
            w.goBack()
        } else {
            finish()
        }
    }

    override fun onDestroy() {
        web?.destroy()
        web = null
        super.onDestroy()
    }

    companion object {
        /** 授权链路日志标签（只记长度，不记 code 明文）。 */
        private const val TAG = "AlipanAuth"
        /** 回调落地用 SharedPreferences 名（MainActivity 读取后清空）。 */
        const val PREFS = "alipan_auth"
        /** 授权页 URL。 */
        const val EXTRA_URL = "auth_url"

        private const val JS_EXTRACT = """(function(){
  try {
    var text = document.body ? document.body.innerText : '';
    if (!/授权码|authorization code/i.test(text)) return '';
    var m = text.match(/(?:授权码|authorization code|code)[^A-Za-z0-9_-]{0,12}([A-Za-z0-9_-]{24,})/i);
    if (m) return m[1];
    var inputs = document.querySelectorAll('input');
    for (var i = 0; i < inputs.length; i++) {
      var v = inputs[i].value || '';
      if (/^[A-Za-z0-9_-]{24,}$/.test(v)) return v;
    }
    return '';
  } catch (e) { return ''; }
})()"""

        private fun extractFromJs(raw: String?): String? {
            if (raw.isNullOrEmpty() || raw == "null") return null
            return raw.trim().trim('"')
        }
    }
}
