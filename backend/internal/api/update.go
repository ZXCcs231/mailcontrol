package api

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/gin-gonic/gin"
)

const (
	defaultGitHubRepo  = "ZXCcs231/mailcontrol"
	releaseCacheTTL    = 5 * time.Minute
	defaultAPIBaseURL  = "https://api.github.com"
)

var (
	githubAPIBase    = defaultAPIBaseURL
	releaseMetaHTTP  = &http.Client{Timeout: 15 * time.Second}
	releaseCacheMu   sync.Mutex
	releaseCacheByID = map[string]cachedRelease{}
)

type cachedRelease struct {
	info      AppUpdateInfo
	expiresAt time.Time
}

// AppUpdateAsset 描述单个平台发行包资产。
type AppUpdateAsset struct {
	Name        string `json:"name"`
	Size        int64  `json:"size"`
	DownloadURL string `json:"download_url"`
	ProxyPath   string `json:"proxy_path"`
}

// AppUpdateAssets 按平台分类返回可用安装包。
type AppUpdateAssets struct {
	Android *AppUpdateAsset `json:"android,omitempty"`
	Windows *AppUpdateAsset `json:"windows,omitempty"`
}

// AppUpdateInfo 为客户端提供的统一更新检查响应。
type AppUpdateInfo struct {
	TagName     string          `json:"tag_name"`
	Version     string          `json:"version"`
	Name        string          `json:"name"`
	Notes       string          `json:"notes"`
	PublishedAt string          `json:"published_at"`
	HTMLURL     string          `json:"html_url"`
	Assets      AppUpdateAssets `json:"assets"`
}

type githubReleaseResp struct {
	TagName     string `json:"tag_name"`
	Name        string `json:"name"`
	Body        string `json:"body"`
	PublishedAt string `json:"published_at"`
	HTMLURL     string `json:"html_url"`
	Assets      []struct {
		Name               string `json:"name"`
		Size               int64  `json:"size"`
		BrowserDownloadURL string `json:"browser_download_url"`
	} `json:"assets"`
}

// GetLatestAppUpdate 查询 GitHub 最新正式版 Release（带 5 分钟缓存，支持 ?force=1 强制刷新）。
func (s *Server) GetLatestAppUpdate(c *gin.Context) {
	force := c.Query("force") == "1" || strings.EqualFold(c.Query("force"), "true")
	info, err := s.fetchLatestRelease(c.Request.Context(), force)
	if err != nil {
		c.JSON(http.StatusBadGateway, gin.H{"error": "检查远端版本失败: " + err.Error()})
		return
	}
	c.JSON(http.StatusOK, info)
}

// DownloadAppUpdate 通过后端安全流式代理下载当前最新 Release 对应平台的安装包。
func (s *Server) DownloadAppUpdate(c *gin.Context) {
	platform := strings.ToLower(strings.TrimSpace(c.Query("platform")))
	if platform != "android" && platform != "windows" {
		c.JSON(http.StatusBadRequest, gin.H{"error": "platform 参数仅支持 android 或 windows"})
		return
	}

	info, err := s.fetchLatestRelease(c.Request.Context(), false)
	if err != nil {
		c.JSON(http.StatusBadGateway, gin.H{"error": "获取更新信息失败: " + err.Error()})
		return
	}

	var asset *AppUpdateAsset
	if platform == "android" {
		asset = info.Assets.Android
	} else {
		asset = info.Assets.Windows
	}
	if asset == nil || strings.TrimSpace(asset.DownloadURL) == "" {
		c.JSON(http.StatusNotFound, gin.H{"error": "当前最新版本暂未上传该平台安装包"})
		return
	}

	if !isAllowedGitHubDownloadURL(asset.DownloadURL) {
		c.JSON(http.StatusBadGateway, gin.H{"error": "非受信任的下载地址"})
		return
	}

	client := &http.Client{
		Timeout: 10 * time.Minute,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if len(via) >= 6 {
				return fmt.Errorf("重定向次数过多")
			}
			if !isAllowedGitHubDownloadURL(req.URL.String()) {
				return fmt.Errorf("拒绝跳转到非受信任地址: %s", req.URL.Host)
			}
			return nil
		},
	}

	req, err := http.NewRequestWithContext(c.Request.Context(), http.MethodGet, asset.DownloadURL, nil)
	if err != nil {
		c.JSON(http.StatusInternalServerError, gin.H{"error": err.Error()})
		return
	}
	req.Header.Set("User-Agent", "MailControl-Updater")

	resp, err := client.Do(req)
	if err != nil {
		c.JSON(http.StatusBadGateway, gin.H{"error": "拉取远端安装包失败: " + err.Error()})
		return
	}
	defer func() { _ = resp.Body.Close() }()

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		c.JSON(http.StatusBadGateway, gin.H{"error": fmt.Sprintf("远端下载返回状态 %d", resp.StatusCode)})
		return
	}

	safeName := filepath.Base(asset.Name)
	contentType := "application/octet-stream"
	if platform == "android" {
		contentType = "application/vnd.android.package-archive"
	} else if strings.HasSuffix(strings.ToLower(safeName), ".zip") {
		contentType = "application/zip"
	}

	c.Header("Content-Type", contentType)
	c.Header("Content-Disposition", fmt.Sprintf(`attachment; filename="%s"`, safeName))
	c.Header("X-Accel-Buffering", "no")
	c.Header("Cache-Control", "no-store")
	if resp.ContentLength > 0 {
		c.Header("Content-Length", fmt.Sprintf("%d", resp.ContentLength))
	} else if asset.Size > 0 {
		c.Header("Content-Length", fmt.Sprintf("%d", asset.Size))
	}
	c.Status(http.StatusOK)

	_, _ = io.Copy(c.Writer, resp.Body)
}

func (s *Server) githubRepoAndToken() (string, string) {
	repo := defaultGitHubRepo
	token := ""
	if s != nil && s.Cfg != nil {
		if strings.TrimSpace(s.Cfg.GitHubRepo) != "" {
			repo = strings.TrimSpace(s.Cfg.GitHubRepo)
		}
		token = strings.TrimSpace(s.Cfg.GitHubToken)
	}
	return repo, token
}

func (s *Server) fetchLatestRelease(ctx context.Context, force bool) (AppUpdateInfo, error) {
	repo, token := s.githubRepoAndToken()
	cacheKey := githubAPIBase + "|" + repo

	if !force {
		releaseCacheMu.Lock()
		cached, ok := releaseCacheByID[cacheKey]
		releaseCacheMu.Unlock()
		if ok && time.Now().Before(cached.expiresAt) {
			return cached.info, nil
		}
	}

	endpoint := fmt.Sprintf("%s/repos/%s/releases/latest", strings.TrimRight(githubAPIBase, "/"), repo)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return AppUpdateInfo{}, err
	}
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("User-Agent", "MailControl-Updater")
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}

	resp, err := releaseMetaHTTP.Do(req)
	if err != nil {
		return AppUpdateInfo{}, err
	}
	defer func() { _ = resp.Body.Close() }()

	raw, err := io.ReadAll(io.LimitReader(resp.Body, 512*1024))
	if err != nil {
		return AppUpdateInfo{}, err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return AppUpdateInfo{}, fmt.Errorf("GitHub API HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(raw)))
	}

	var gh githubReleaseResp
	if err := json.Unmarshal(raw, &gh); err != nil {
		return AppUpdateInfo{}, err
	}

	info := AppUpdateInfo{
		TagName:     strings.TrimSpace(gh.TagName),
		Version:     strings.TrimPrefix(strings.TrimSpace(gh.TagName), "v"),
		Name:        strings.TrimSpace(gh.Name),
		Notes:       gh.Body,
		PublishedAt: strings.TrimSpace(gh.PublishedAt),
		HTMLURL:     strings.TrimSpace(gh.HTMLURL),
	}
	if info.Name == "" {
		info.Name = info.TagName
	}

	var fallbackZip *AppUpdateAsset
	for _, a := range gh.Assets {
		lower := strings.ToLower(a.Name)
		if info.Assets.Android == nil && strings.HasSuffix(lower, ".apk") {
			info.Assets.Android = &AppUpdateAsset{
				Name:        a.Name,
				Size:        a.Size,
				DownloadURL: a.BrowserDownloadURL,
				ProxyPath:   "/api/app-update/download?platform=android",
			}
			continue
		}
		if strings.HasSuffix(lower, ".zip") {
			asset := &AppUpdateAsset{
				Name:        a.Name,
				Size:        a.Size,
				DownloadURL: a.BrowserDownloadURL,
				ProxyPath:   "/api/app-update/download?platform=windows",
			}
			if strings.Contains(lower, "windows") && info.Assets.Windows == nil {
				info.Assets.Windows = asset
			} else if fallbackZip == nil {
				fallbackZip = asset
			}
		}
	}
	if info.Assets.Windows == nil {
		info.Assets.Windows = fallbackZip
	}

	releaseCacheMu.Lock()
	releaseCacheByID[cacheKey] = cachedRelease{
		info:      info,
		expiresAt: time.Now().Add(releaseCacheTTL),
	}
	releaseCacheMu.Unlock()

	return info, nil
}

func isAllowedGitHubDownloadURL(rawURL string) bool {
	if githubAPIBase != defaultAPIBaseURL && strings.HasPrefix(rawURL, githubAPIBase) {
		return true
	}
	u, err := url.Parse(rawURL)
	if err != nil || u.Scheme != "https" {
		return false
	}
	host := strings.ToLower(u.Hostname())
	return host == "github.com" ||
		strings.HasSuffix(host, ".github.com") ||
		host == "githubusercontent.com" ||
		strings.HasSuffix(host, ".githubusercontent.com")
}
