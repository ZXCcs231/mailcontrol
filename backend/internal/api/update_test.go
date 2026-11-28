package api

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
)

func TestAppUpdateLatestCacheForceAndDownloadProxy(t *testing.T) {
	var apiHits int32
	var srvURL string
	mockGH := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/repos/ZXCcs231/mailcontrol/releases/latest":
			hits := atomic.AddInt32(&apiHits, 1)
			tag := "v1.3.0"
			if hits > 1 {
				tag = "v1.3.1"
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"tag_name":     tag,
				"name":         "MailControl " + tag,
				"body":         "更新日志内容",
				"published_at": "2026-11-29T00:00:00Z",
				"html_url":     "https://github.com/ZXCcs231/mailcontrol/releases/tag/" + tag,
				"assets": []map[string]any{
					{
						"name":                 "MailControl-" + tag + "-android.apk",
						"size":                 12,
						"browser_download_url": srvURL + "/download/app.apk",
					},
					{
						"name":                 "MailControl-" + tag + "-windows-x64.zip",
						"size":                 10,
						"browser_download_url": srvURL + "/download/win.zip",
					},
				},
			})
		case "/download/app.apk":
			w.Header().Set("Content-Length", "12")
			_, _ = w.Write([]byte("APK_PAYLOAD!"))
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer mockGH.Close()
	srvURL = mockGH.URL

	prevBase := githubAPIBase
	githubAPIBase = mockGH.URL
	defer func() { githubAPIBase = prevBase }()

	releaseCacheMu.Lock()
	releaseCacheByID = map[string]cachedRelease{}
	releaseCacheMu.Unlock()

	h := setupTestRouter(t)

	// 首次请求拉取远端
	w := doReq(t, h, "GET", "/api/app-update/latest", "", nil)
	if w.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", w.Code, w.Body.String())
	}
	var info AppUpdateInfo
	if err := json.Unmarshal(w.Body.Bytes(), &info); err != nil {
		t.Fatalf("unmarshal error: %v", err)
	}
	if info.TagName != "v1.3.0" || info.Version != "1.3.0" {
		t.Fatalf("unexpected version info: %+v", info)
	}
	if info.Assets.Android == nil || info.Assets.Windows == nil {
		t.Fatalf("expected both android & windows assets: %+v", info.Assets)
	}

	// 第二次请求命中缓存
	w2 := doReq(t, h, "GET", "/api/app-update/latest", "", nil)
	if w2.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d", w2.Code)
	}
	if atomic.LoadInt32(&apiHits) != 1 {
		t.Fatalf("expected 1 cached hit, got %d", apiHits)
	}

	// ?force=1 强制刷新
	w3 := doReq(t, h, "GET", "/api/app-update/latest?force=1", "", nil)
	if w3.Code != http.StatusOK {
		t.Fatalf("expected 200 on force, got %d", w3.Code)
	}
	var info2 AppUpdateInfo
	_ = json.Unmarshal(w3.Body.Bytes(), &info2)
	if info2.TagName != "v1.3.1" {
		t.Fatalf("expected refreshed v1.3.1, got %s", info2.TagName)
	}

	// 测试代理流式下载 APK
	w4 := doReq(t, h, "GET", "/api/app-update/download?platform=android", "", nil)
	if w4.Code != http.StatusOK {
		t.Fatalf("expected 200 on proxy download, got %d: %s", w4.Code, w4.Body.String())
	}
	if w4.Body.String() != "APK_PAYLOAD!" {
		t.Fatalf("unexpected body: %q", w4.Body.String())
	}
	if w4.Header().Get("Content-Disposition") == "" {
		t.Fatalf("expected Content-Disposition header")
	}

	// 验证 SSRF 校验拒绝非 GitHub 地址
	githubAPIBase = defaultAPIBaseURL
	if isAllowedGitHubDownloadURL("http://127.0.0.1:8080/evil.apk") {
		t.Fatalf("should reject localhost HTTP URL")
	}
	if !isAllowedGitHubDownloadURL("https://objects.githubusercontent.com/github-production-release-asset/123") {
		t.Fatalf("should allow GitHub release CDN URL")
	}
}
