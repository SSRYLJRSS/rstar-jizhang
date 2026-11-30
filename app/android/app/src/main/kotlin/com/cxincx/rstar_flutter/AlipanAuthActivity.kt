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
 * 阿里云盘网页授权页（WP-23c，RP-42 加固）。
 *
 * 在应用内 WebView 打开开放平台的 `oauth/authorize`（`redirect_uri=oob`）：
 * 用户在网页里登录/授权后，页面 URL 或正文里会出现授权码，本页自动提取并
 * 经 [MainActivity.deliverAuth] 回传 Flutter——用户不需要复制任何码。
 *
 * 同时兼容外部 deep link 直接带 `code` 拉起（scheme `ypauth<client_id>`）的情况。
 *
 * 安全约束（RP-42 / ADR-0025）：
 * - 任何回调都必须绑定一次性 `state`，并对 deep link 校验 scheme；
 * - WebView 内跳转只信任阿里云盘官方主机（官方 OOB 页面不回传 state 时的绑定例外）；
 * - 日志不记录完整 URL / query / code，只记录固定事件名与长度；
 * - 同一 Activity 实例只允许完成一次授权（防重放）。
 */
class AlipanAuthActivity : Activity() {

    private var web: WebView? = null
    private var expectedState: String? = null
    private var consumed = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        expectedState = intent?.getStringExtra(EXTRA_STATE)
            ?: getSharedPreferences(PREFS, MODE_PRIVATE)
                .getString(KEY_EXPECTED_STATE, null)
        if (expectedState.isNullOrEmpty()) {
            Log.w(TAG, "auth aborted: missing expected state")
            finish()
            return
        }
        // 外部 deep link 直接带 code（移动应用注册方式）：只接受 ACTION_VIEW + 本应用 scheme。
        if (intent?.action == Intent.ACTION_VIEW) {
            if (handleUri(intent?.data, fromDeepLink = true)) return
            Log.w(TAG, "rejected inbound deep link")
            finish()
            return
        }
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
            ): Boolean = handleUri(request.url, fromDeepLink = false)

            @Suppress("DEPRECATION")
            override fun shouldOverrideUrlLoading(v: WebView, url: String): Boolean =
                handleUri(Uri.parse(url), fromDeepLink = false)

            override fun onPageFinished(v: WebView, url: String?) {
                Log.i(TAG, "page finished")
                if (url != null && handleUri(Uri.parse(url), fromDeepLink = false)) return
                // 兜底：oob 结果页把授权码显示在正文/输入框里时自动提取。
                // 只在当前页面仍属于官方主机、且本次会话未消费时接受。
                val current = v.url ?: url
                if (current.isNullOrEmpty() || !isTrustedHost(Uri.parse(current))) {
                    Log.w(TAG, "skip js extract: untrusted page host")
                    return
                }
                v.evaluateJavascript(JS_EXTRACT) { raw ->
                    val code = extractFromJs(raw)
                    Log.i(
                        TAG,
                        "js extract found=${!code.isNullOrEmpty()} len=${code?.length ?: 0}"
                    )
                    if (!code.isNullOrEmpty()) finishWith(code, null, expectedState)
                }
            }
        }
        setContentView(view)
        view.loadUrl(url)
    }

    /** singleTask 复用实例时，新 deep link 走同一套校验/消费逻辑。 */
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        if (intent.action == Intent.ACTION_VIEW) {
            if (!handleUri(intent.data, fromDeepLink = true)) {
                Log.w(TAG, "rejected onNewIntent deep link")
            }
        }
    }

    /**
     * 识别并校验 code/error；返回 true 表示已处理并结束。
     *
     * [fromDeepLink] 为 true 时要求 scheme 与本应用回调 scheme 完全一致且 state 匹配；
     * WebView 内跳转则只信任官方主机，页面若携带 state 也必须匹配。
     */
    private fun handleUri(uri: Uri?, fromDeepLink: Boolean): Boolean {
        if (uri == null) return false
        val code = uri.getQueryParameter("code")
        val error = uri.getQueryParameter("error")
            ?: uri.getQueryParameter("error_description")
        if (code.isNullOrEmpty() && error.isNullOrEmpty()) return false
        if (fromDeepLink) {
            if (!isOurCallbackUri(uri)) {
                Log.w(TAG, "rejected deep link: scheme mismatch")
                return false
            }
            if (!isValidState(uri.getQueryParameter("state"))) {
                Log.w(TAG, "rejected deep link: state mismatch")
                return false
            }
        } else {
            if (!isTrustedHost(uri)) {
                Log.w(TAG, "rejected webview uri: untrusted host")
                return false
            }
            val state = uri.getQueryParameter("state")
            if (state != null && !isValidState(state)) {
                Log.w(TAG, "rejected webview uri: state mismatch")
                return false
            }
        }
        if (!code.isNullOrEmpty()) {
            finishWith(code, null, expectedState)
            return true
        }
        finishWith(null, error, expectedState)
        return true
    }

    /** deep link scheme 必须与 manifest 过滤器使用同一个值。 */
    private fun isOurCallbackUri(uri: Uri): Boolean {
        val scheme = getString(R.string.alipan_auth_scheme)
        return uri.scheme?.equals(scheme, ignoreCase = true) == true
    }

    /** WebView 只信任阿里云盘官方主机，避免任意页面注入 code。 */
    private fun isTrustedHost(uri: Uri): Boolean {
        val host = uri.host?.lowercase() ?: return false
        return host == "alipan.com" ||
            host.endsWith(".alipan.com") ||
            host == "alipan.com.cn" ||
            host.endsWith(".alipan.com.cn")
    }

    private fun isValidState(state: String?): Boolean {
        val expected = expectedState ?: return false
        return state != null && state.isNotEmpty() && state == expected
    }

    private fun finishWith(code: String?, error: String?, state: String?) {
        if (consumed) return
        consumed = true
        Log.i(TAG, "auth finished hasCode=${code != null} hasError=${error != null}")
        getSharedPreferences(PREFS, MODE_PRIVATE).edit().apply {
            if (code != null) putString("code", code) else remove("code")
            if (error != null) putString("error", error) else remove("error")
            if (state != null) putString("state", state) else remove("state")
            remove(KEY_EXPECTED_STATE)
        }.apply()
        MainActivity.deliverAuth(code, error, state)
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
        /** 授权链路日志标签（只记事件与长度，不记 code/URL 明文）。 */
        private const val TAG = "AlipanAuth"
        /** 回调落地用 SharedPreferences 名（MainActivity 读取后清空）。 */
        const val PREFS = "alipan_auth"
        /** 授权页 URL。 */
        const val EXTRA_URL = "auth_url"
        /** 本次授权会话的一次性 state。 */
        const val EXTRA_STATE = "auth_state"
        /** 进程被杀期间仍可用于校验回调的预期 state 键。 */
        const val KEY_EXPECTED_STATE = "expected_state"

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
