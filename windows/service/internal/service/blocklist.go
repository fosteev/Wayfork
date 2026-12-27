package service

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"wayfork/service/internal/core"
)

const (
	blockListDownloadTimeout = 60 * time.Second
	blockListCompileTimeout  = 60 * time.Second
	renameRetryDelay         = 200 * time.Millisecond
	// blockListFirstCheck comes soon after the app has connected: when both start with the
	// PC, the network may not be up for the first attempt.
	blockListFirstCheck = time.Minute
	// blockListCheckInterval: how often the service looks whether an update is due. Hourly,
	// so a failed attempt is retried and a sleeping PC catches up.
	blockListCheckInterval = time.Hour
)

// BlockLists keeps the block list sing-box reads (F18; docs/design/08-windows.md, "Block
// list updates"): a copy in run\, seeded from the one the MSI installs and replaced by
// updates. sing-box watches the file, so a replacement takes effect without a restart.
type BlockLists struct {
	env  Environment
	hub  *Hub
	deps Dependencies
	// fetch downloads the current list; replaced in tests.
	fetch func(ctx context.Context) ([]byte, error)

	// updateMu serializes updates and is held through the download; mu guards the files and
	// endDaily and is only held for moments, so an apply never waits for a slow server.
	updateMu sync.Mutex
	mu       sync.Mutex
	// endDaily stops the daily update; nil before the first SetDaily.
	endDaily context.CancelFunc
	// lastError is why the last update failed; guarded by updateMu.
	lastError string
}

// NewBlockLists makes the keeper; it touches no file until asked.
func NewBlockLists(env Environment, hub *Hub, deps Dependencies) *BlockLists {
	return &BlockLists{env: env, hub: hub, deps: deps, fetch: fetchBlockList}
}

func fetchBlockList(ctx context.Context) ([]byte, error) {
	return download(ctx, blockListClient(), core.BlockListURL)
}

// blockListClient opens a new connection for every attempt: one kept from before a change
// of network is dead and would only time out.
func blockListClient() *http.Client {
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.DisableKeepAlives = true
	return &http.Client{Transport: transport, CheckRedirect: httpsOnly}
}

// refusal is an error of our own making, with nothing of the server's text in it.
type refusal string

func (r refusal) Error() string { return string(r) }

// httpsOnly refuses a redirect that would leave https, before it is followed.
func httpsOnly(next *http.Request, via []*http.Request) error {
	if next.URL.Scheme != "https" {
		return refusal("the server redirected away from https")
	}
	if len(via) >= 5 {
		return refusal("too many redirects")
	}
	return nil
}

func download(ctx context.Context, client *http.Client, address string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, blockListDownloadTimeout)
	defer cancel()
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, address, nil)
	if err != nil {
		return nil, err
	}
	request.Header.Set("User-Agent", "Wayfork")
	response, err := client.Do(request)
	if err != nil {
		return nil, err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return nil, refusal(fmt.Sprintf("the server answered %d", response.StatusCode))
	}
	// One byte past the limit, so an oversized file is refused and not cut short.
	return io.ReadAll(io.LimitReader(response.Body, core.MaxBlockListBytes+1))
}

// Path is the compiled list sing-box is pointed at.
func (b *BlockLists) Path() string { return b.env.RunPath(core.BlockListFile) }

// Prepare makes sure Path holds the newest list at hand and returns it. An installed
// list newer than the downloaded one (after an upgrade) replaces it.
func (b *BlockLists) Prepare() (string, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.Path(), b.prepareLocked()
}

func (b *BlockLists) prepareLocked() error {
	// Plans name the installed file and are refused without it, so a copy alone does not
	// count as an available list.
	if _, err := os.Stat(b.env.BlockListPath()); err != nil {
		return fmt.Errorf("no installed block list: %w", err)
	}
	if _, err := os.Stat(b.Path()); err == nil {
		if !core.NewerBlockList(b.installed().Version, b.current().Version) {
			return nil
		}
	}
	return b.seedLocked()
}

// seedLocked puts the installed list in use.
func (b *BlockLists) seedLocked() error {
	bundled, err := os.ReadFile(b.env.BlockListPath())
	if err != nil {
		return fmt.Errorf("no installed block list: %w", err)
	}
	return b.replaceLocked(b.installed(), func() error {
		return core.WriteFileAtomic(b.Path(), bundled, 0o600)
	})
}

// replaceLocked swaps the list and its sidecar. The sidecar goes first: a crash in
// between leaves a list without one, which Prepare replaces, and never a list described
// as another.
func (b *BlockLists) replaceLocked(sidecar core.BlockListSidecar, put func() error) error {
	previous := b.current()
	if err := os.Remove(b.sidecarPath()); err != nil && !os.IsNotExist(err) {
		return err
	}
	if err := put(); err != nil {
		return errors.Join(err, b.writeSidecar(previous))
	}
	return b.writeSidecar(sidecar)
}

// Status describes the list in use.
func (b *BlockLists) Status() core.BlockListStatus {
	b.mu.Lock()
	defer b.mu.Unlock()
	if err := b.prepareLocked(); err != nil {
		return core.BlockListStatus{}
	}
	return core.BlockListStatus{Available: true, BlockListSidecar: b.current()}
}

// Update downloads the standard list, checks and compiles it, and only then replaces the
// one in use. Any failure leaves the current list as it was.
func (b *BlockLists) Update(ctx context.Context) core.BlockListUpdateResult {
	b.updateMu.Lock()
	defer b.updateMu.Unlock()
	changed, err := b.update(ctx)
	return b.result(changed, err, true)
}

// SetDaily turns the daily update on or off, whether Wayfork is On or Off. An update that
// is due runs right away. ctx is the connection of the app: when the app quits, the daily
// update ends with it, a running one included.
func (b *BlockLists) SetDaily(ctx context.Context, enabled bool) core.BlockListUpdateResult {
	ctx, end := context.WithCancel(ctx)
	b.mu.Lock()
	if b.endDaily != nil {
		b.endDaily()
	}
	b.endDaily = end
	b.mu.Unlock()
	if !enabled {
		end()
		return core.BlockListUpdateResult{Status: b.Status()}
	}
	result := b.updateIfDue(ctx, true)
	go b.keepUpdated(ctx)
	return result
}

func (b *BlockLists) keepUpdated(ctx context.Context) {
	wait := blockListFirstCheck
	for {
		select {
		case <-ctx.Done():
			return
		case <-b.deps.Clock.After(wait):
		}
		b.updateIfDue(ctx, false)
		wait = blockListCheckInterval
	}
}

// updateIfDue decides under updateMu, so it does not repeat an update that ran while it
// waited. asked says that the app waits for the answer.
func (b *BlockLists) updateIfDue(ctx context.Context, asked bool) core.BlockListUpdateResult {
	b.updateMu.Lock()
	defer b.updateMu.Unlock()
	status := b.Status()
	if ctx.Err() != nil || !status.DueForUpdate(b.deps.Clock.Now()) {
		return core.BlockListUpdateResult{Status: status}
	}
	changed, err := b.update(ctx)
	if err != nil && ctx.Err() != nil { // Ended on purpose: no failure to report.
		return core.BlockListUpdateResult{Status: b.Status()}
	}
	return b.result(changed, err, asked)
}

func (b *BlockLists) result(changed bool, err error, asked bool) core.BlockListUpdateResult {
	result := core.BlockListUpdateResult{Changed: changed && err == nil, Status: b.Status()}
	if err != nil {
		result.Error = err.Error()
	}
	// Every failure the app is told about, as its page points to the log. The retries in
	// the background once per reason: a PC without internet is retried every hour.
	if err != nil && (asked || result.Error != b.lastError) {
		b.hub.Log(core.LogLevelWarning, "block list update failed: "+result.Error)
	}
	b.lastError = result.Error
	if result.Changed {
		b.hub.Log(core.LogLevelInfo, fmt.Sprintf("block list updated: %d entries", result.Status.Entries))
	}
	return result
}

func (b *BlockLists) update(ctx context.Context) (bool, error) {
	if _, err := b.Prepare(); err != nil {
		return false, err
	}
	data, err := b.fetch(ctx)
	if err != nil {
		return false, fmt.Errorf("download failed: %w", err)
	}
	list, err := core.ParseBlockList(data)
	if err != nil {
		return false, fmt.Errorf("the downloaded list was refused: %w", err)
	}
	current := b.Status()
	if !core.NewerBlockList(list.Version, current.Version) {
		return false, b.markChecked()
	}
	return true, b.install(ctx, list, core.BlockListSidecar{
		Name: current.Name, Homepage: current.Homepage, License: current.License,
		Version: list.Version, Entries: list.Count(),
	})
}

// markChecked notes that the list in use is still the latest.
func (b *BlockLists) markChecked() error {
	b.mu.Lock()
	defer b.mu.Unlock()
	sidecar := b.current()
	now := core.NewTimestamp(b.deps.Clock.Now())
	sidecar.CheckedAt = &now
	return b.writeSidecar(sidecar)
}

// install compiles the list and puts it in use, described by the sidecar.
func (b *BlockLists) install(ctx context.Context, list core.ParsedBlockList, sidecar core.BlockListSidecar) error {
	compiled := b.Path() + ".new"
	defer os.Remove(compiled)
	if err := b.compile(ctx, list, compiled); err != nil {
		return err
	}
	now := core.NewTimestamp(b.deps.Clock.Now())
	sidecar.UpdatedAt, sidecar.CheckedAt = &now, &now
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.replaceLocked(sidecar, func() error { return renameOverOpen(compiled, b.Path()) })
}

// renameOverOpen retries for a moment: Windows refuses to replace a file somebody has
// open, and sing-box or a virus scanner may be reading either one.
func renameOverOpen(from, to string) error {
	var err error
	for range 5 {
		if err = os.Rename(from, to); err == nil {
			return nil
		}
		time.Sleep(renameRetryDelay)
	}
	return fmt.Errorf("cannot replace the list: %w", err)
}

// compile turns the list into a .srs at `compiled` with the bundled sing-box.
func (b *BlockLists) compile(ctx context.Context, list core.ParsedBlockList, compiled string) error {
	if !b.env.DevMode && b.deps.Binaries != nil {
		if _, err := b.deps.Binaries.Validate(b.env.SingBoxPath()); err != nil {
			return errors.New("refusing to run an untrusted sing-box")
		}
	}
	source, err := core.BlockListSource(list)
	if err != nil {
		return err
	}
	sourcePath := b.env.RunPath("block-ads.source.json")
	defer os.Remove(sourcePath)
	if err := core.WriteFileAtomic(sourcePath, source, 0o600); err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(ctx, blockListCompileTimeout)
	defer cancel()
	result, err := b.deps.Processes.Run(ctx, ProcessSpec{
		Executable: b.env.SingBoxPath(),
		Args:       []string{"rule-set", "compile", "--output", compiled, sourcePath},
		WorkingDir: b.env.Layout.Dir,
	})
	if err != nil {
		return fmt.Errorf("cannot run sing-box: %w", err)
	}
	if !result.Succeeded() {
		return fmt.Errorf("sing-box could not compile the list: %s", result.Output())
	}
	info, err := os.Stat(compiled)
	if err != nil || info.Size() == 0 {
		return errors.New("sing-box wrote no list")
	}
	return nil
}

func (b *BlockLists) sidecarPath() string { return b.env.RunPath(core.BlockListInfoFile) }

// current describes the list in use, installed the one the MSI brought.
func (b *BlockLists) current() core.BlockListSidecar { return readSidecar(b.sidecarPath()) }

func (b *BlockLists) installed() core.BlockListSidecar {
	return readSidecar(filepath.Join(filepath.Dir(b.env.BlockListPath()), core.BlockListInfoFile))
}

func (b *BlockLists) writeSidecar(sidecar core.BlockListSidecar) error {
	data, err := core.MarshalWire(sidecar)
	if err != nil {
		return err
	}
	return core.WriteFileAtomic(b.sidecarPath(), data, 0o600)
}

// readSidecar returns what the sidecar says; a missing or odd one is empty, which
// counts as the oldest version.
func readSidecar(path string) core.BlockListSidecar {
	var sidecar core.BlockListSidecar
	data, err := os.ReadFile(path)
	if err != nil || json.Unmarshal(data, &sidecar) != nil {
		return core.BlockListSidecar{}
	}
	return sidecar
}

// GetBlockList describes the block list in use (F18).
func (s *Supervisor) GetBlockList(context.Context) core.BlockListStatus {
	return s.blockLists.Status()
}

// UpdateBlockList downloads and installs a newer block list. It runs beside apply: the
// file is replaced atomically and sing-box reloads it on its own.
func (s *Supervisor) UpdateBlockList(ctx context.Context) core.BlockListUpdateResult {
	return s.blockLists.Update(ctx)
}

// SetBlockListDaily turns the daily update on or off for as long as the app is connected.
func (s *Supervisor) SetBlockListDaily(ctx context.Context, daily core.BlockListDaily) core.BlockListUpdateResult {
	return s.blockLists.SetDaily(ctx, daily.Enabled)
}

// useCurrentBlockList points the block rule-set at the list in use: plans name the
// installed file, updates live in run\.
func (e *SingBoxEngine) useCurrentBlockList(config string) string {
	if e.blockLists == nil || !strings.Contains(config, core.BlockListRuleSetTag) {
		return config
	}
	path, err := e.blockLists.Prepare()
	if err == nil {
		var replaced string
		if replaced, err = core.ReplaceRuleSetPath(config, e.env.BlockListPath(), path); err == nil {
			return replaced
		}
	}
	e.hub.Log(core.LogLevelWarning, "using the installed block list: "+err.Error())
	return config
}
