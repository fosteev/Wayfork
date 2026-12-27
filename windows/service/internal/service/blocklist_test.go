package service

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"wayfork/service/internal/core"
)

// A redirect to http is refused before anything is fetched from there.
func TestDownloadStaysOnHTTPS(t *testing.T) {
	plainAsked := false
	plain := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { plainAsked = true }))
	defer plain.Close()
	secure := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/away":
			http.Redirect(w, r, plain.URL, http.StatusFound)
		case "/moved":
			http.Redirect(w, r, "/list", http.StatusFound)
		default:
			fmt.Fprint(w, "ads.example")
		}
	}))
	defer secure.Close()
	client := secure.Client()
	client.CheckRedirect = httpsOnly

	if data, err := download(context.Background(), client, secure.URL+"/moved"); err != nil || string(data) != "ads.example" {
		t.Errorf("https redirect: %q, %v", data, err)
	}
	if _, err := download(context.Background(), client, secure.URL+"/away"); err == nil || plainAsked {
		t.Errorf("http redirect: %v, followed %v", err, plainAsked)
	}
}

// A service start wipes run\ but keeps the downloaded list; one whose sidecar is gone (a
// crash during a swap) is replaced by the installed one.
func TestDownloadedListSurvivesARestart(t *testing.T) {
	supervisor, _, _, _, _, env := newTestSupervisor(t)
	install(t, env, "installed", "202609150000")
	lists := supervisor.blockLists
	lists.deps.Processes = &compiler{}
	lists.fetch = func(context.Context) ([]byte, error) { return downloaded("202612251240"), nil }
	if result := lists.Update(context.Background()); result.Error != "" {
		t.Fatal(result.Error)
	}

	supervisor.Bootstrap(context.Background())
	if status := lists.Status(); status.Version != "202612251240" {
		t.Errorf("after a restart: %+v", status)
	}

	if err := os.Remove(env.RunPath(core.BlockListInfoFile)); err != nil {
		t.Fatal(err)
	}
	if status := lists.Status(); status.Version != "202609150000" || contents(t, lists.Path()) != "installed" {
		t.Errorf("without a sidecar: %+v", status)
	}
}

// A file somebody has open for a moment does not fail the update.
func TestRenameTriesAgain(t *testing.T) {
	from, to := filepath.Join(t.TempDir(), "new"), filepath.Join(t.TempDir(), "list")
	time.AfterFunc(renameRetryDelay/2, func() { os.WriteFile(from, []byte("list"), 0o600) })
	if err := renameOverOpen(from, to); err != nil || contents(t, to) != "list" {
		t.Error(err)
	}
}

// Turn Off cleans up run\ while an update may be compiling there.
func TestTurnOffDoesNotBreakARunningUpdate(t *testing.T) {
	supervisor, _, _, _, _, env := newTestSupervisor(t)
	install(t, env, "installed", "202609150000")
	lists := supervisor.blockLists
	lists.deps.Processes = &compiler{after: func() { supervisor.Stop(context.Background()) }}
	lists.fetch = func(context.Context) ([]byte, error) { return downloaded("202612251240"), nil }

	result := lists.Update(context.Background())
	if result.Error != "" || !result.Changed || result.Status.Version != "202612251240" {
		t.Errorf("%+v", result)
	}
}

// compiler stands in for `sing-box rule-set compile`.
type compiler struct {
	ProcessRunner
	fails bool
	// after runs once the compiled file is written.
	after func()
}

func (c *compiler) Run(_ context.Context, spec ProcessSpec) (CommandResult, error) {
	if c.fails {
		return CommandResult{ExitCode: 1, Lines: []string{"bad rule-set"}}, nil
	}
	err := os.WriteFile(spec.Args[3], []byte("compiled "+filepath.Base(spec.Args[4])), 0o600)
	if c.after != nil {
		c.after()
	}
	return CommandResult{}, err
}

func downloaded(version string) []byte {
	var text strings.Builder
	fmt.Fprintf(&text, "# Version: %s\n# Entries: %d\n", version, core.MinBlockListEntries)
	for i := range core.MinBlockListEntries {
		fmt.Fprintf(&text, "ad%d.example.com\n", i)
	}
	return []byte(text.String())
}

func newTestBlockLists(t *testing.T) (*BlockLists, *compiler) {
	t.Helper()
	root := t.TempDir()
	env := Environment{
		InstallDir: filepath.Join(root, "install"),
		Layout:     core.DefaultLayout(filepath.Join(root, "data")),
		DevMode:    true,
	}
	install(t, env, "installed", "202609150000")
	if err := env.PrepareDirectories(); err != nil {
		t.Fatal(err)
	}
	runner := &compiler{}
	clock := &fakeClock{now: time.Date(2026, 12, 25, 12, 0, 0, 0, time.UTC)}
	hub := NewHub(filepath.Join(root, "logs"), clock)
	t.Cleanup(hub.Close)
	return NewBlockLists(env, hub, Dependencies{Processes: runner, Clock: clock}), runner
}

func install(t *testing.T, env Environment, contents, version string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(env.BlockListPath()), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(env.BlockListPath(), []byte(contents), 0o600); err != nil {
		t.Fatal(err)
	}
	sidecar := fmt.Sprintf(`{"name":"oisd small","version":%q,"entries":5}`, version)
	sidecarPath := filepath.Join(filepath.Dir(env.BlockListPath()), core.BlockListInfoFile)
	if err := os.WriteFile(sidecarPath, []byte(sidecar), 0o600); err != nil {
		t.Fatal(err)
	}
}

func contents(t *testing.T, path string) string {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func TestBlockListUpdateReplacesTheList(t *testing.T) {
	lists, _ := newTestBlockLists(t)
	lists.fetch = func(context.Context) ([]byte, error) { return downloaded("202612251240"), nil }

	result := lists.Update(context.Background())

	if !result.Changed || result.Error != "" || result.Status.Version != "202612251240" ||
		result.Status.Entries != core.MinBlockListEntries || result.Status.UpdatedAt == nil {
		t.Fatalf("result %+v", result)
	}
	if got := contents(t, lists.Path()); got != "compiled block-ads.source.json" {
		t.Errorf("list is %q", got)
	}
	// The same version again: only the check time moves.
	again := lists.Update(context.Background())
	if again.Changed || again.Error != "" || again.Status.CheckedAt == nil {
		t.Fatalf("second result %+v", again)
	}
}

func TestBlockListFailedUpdateKeepsTheList(t *testing.T) {
	for name, prepare := range map[string]func(*BlockLists, *compiler){
		"offline": func(b *BlockLists, _ *compiler) {
			b.fetch = func(context.Context) ([]byte, error) { return nil, errors.New("no network") }
		},
		"error page": func(b *BlockLists, _ *compiler) {
			b.fetch = func(context.Context) ([]byte, error) { return []byte("<html></html>\n"), nil }
		},
		"compile error": func(b *BlockLists, c *compiler) {
			c.fails = true
			b.fetch = func(context.Context) ([]byte, error) { return downloaded("202612251240"), nil }
		},
	} {
		t.Run(name, func(t *testing.T) {
			lists, runner := newTestBlockLists(t)
			prepare(lists, runner)

			result := lists.Update(context.Background())

			if result.Changed || result.Error == "" || result.Status.Version != "202609150000" {
				t.Fatalf("result %+v", result)
			}
			if got := contents(t, lists.Path()); got != "installed" {
				t.Errorf("list is %q", got)
			}
		})
	}
}

func TestBlockListNewerInstalledListWins(t *testing.T) {
	lists, _ := newTestBlockLists(t)
	lists.fetch = func(context.Context) ([]byte, error) { return downloaded("202610010000"), nil }
	lists.Update(context.Background())

	install(t, lists.env, "upgraded", "202611010000")

	if status := lists.Status(); status.Version != "202611010000" || contents(t, lists.Path()) != "upgraded" {
		t.Fatalf("status %+v", status)
	}
}

// A slow download must not hold up turning routing on, and the applied config reads the
// service's copy of the list.
func TestApplyDuringADownloadUsesTheCopy(t *testing.T) {
	supervisor, _, _, _, _, env := newTestSupervisor(t)
	install(t, env, "installed", "202609150000")
	downloading := make(chan struct{})
	release := make(chan struct{})
	supervisor.blockLists.fetch = func(context.Context) ([]byte, error) {
		close(downloading)
		<-release
		return nil, errors.New("too slow")
	}
	updated := make(chan struct{})
	go func() {
		defer close(updated)
		supervisor.UpdateBlockList(context.Background())
	}()
	<-downloading
	defer func() {
		close(release)
		<-updated
	}()

	path, err := core.MarshalWire(env.BlockListPath())
	if err != nil {
		t.Fatal(err)
	}
	plan := testPlan(nil, map[string]string{}, fmt.Sprintf(
		`{"route":{"rule_set":[{"type":"local","tag":"block-ads","format":"binary","path":%s}]}}`, path))
	applied := make(chan core.ApplyResult, 1)
	go func() { applied <- supervisor.Apply(context.Background(), plan) }()
	select {
	case result := <-applied:
		if !result.OK {
			t.Fatalf("apply failed: %+v", result.Error)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("apply waited for the download")
	}
	copied, err := core.MarshalWire(supervisor.blockLists.Path())
	if err != nil {
		t.Fatal(err)
	}
	if config := contents(t, env.RunPath(core.SingBoxConfig)); !strings.Contains(config, string(copied)) {
		t.Errorf("config does not read the copy: %s", config)
	}
}

func TestBlockListWithoutTheInstalledFileIsUnavailable(t *testing.T) {
	lists, _ := newTestBlockLists(t)
	lists.Status()
	if err := os.Remove(lists.env.BlockListPath()); err != nil {
		t.Fatal(err)
	}
	if lists.Status().Available {
		t.Error("available although plans would be refused")
	}
}

// A sidecar without a version counts as the oldest, so the installed list takes over.
func TestListWithoutVersionGivesWay(t *testing.T) {
	lists, _ := newTestBlockLists(t)
	lists.Status()
	if err := os.WriteFile(lists.Path(), []byte("other"), 0o600); err != nil {
		t.Fatal(err)
	}
	sidecar := `{"entries":1}`
	if err := os.WriteFile(lists.sidecarPath(), []byte(sidecar), 0o600); err != nil {
		t.Fatal(err)
	}
	if status := lists.Status(); status.Version != "202609150000" || contents(t, lists.Path()) != "installed" {
		t.Errorf("%+v", status)
	}
}

// Every attempt opens its own connection, and redirects stay checked.
func TestBlockListClientKeepsNoConnection(t *testing.T) {
	client := blockListClient()
	if !client.Transport.(*http.Transport).DisableKeepAlives || client.CheckRedirect == nil {
		t.Errorf("%+v", client)
	}
}

// "See Logs" holds for the same failure twice in a row.
func TestEveryAskedFailureIsLogged(t *testing.T) {
	lists, _ := newTestBlockLists(t)
	failures := countFailures(lists.hub)
	lists.fetch = func(context.Context) ([]byte, error) { return nil, errors.New("no network") }

	lists.Update(context.Background())
	lists.Update(context.Background())

	deadline := time.Now().Add(5 * time.Second)
	for failures.Load() < 2 && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if got := failures.Load(); got != 2 {
		t.Errorf("logged %d times", got)
	}
}
