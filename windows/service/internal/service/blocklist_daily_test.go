package service

import (
	"context"
	"errors"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"wayfork/service/internal/core"
)

type server struct {
	version atomic.Value
	offline atomic.Bool
	asked   atomic.Int32
}

func (s *server) fetch(context.Context) ([]byte, error) {
	s.asked.Add(1)
	if s.offline.Load() {
		return nil, errors.New("no such host")
	}
	return downloaded(s.version.Load().(string)), nil
}

func newDailyBlockLists(t *testing.T) (*BlockLists, *server) {
	t.Helper()
	lists, _ := newTestBlockLists(t)
	lists.deps.Clock = SystemClock
	remote := &server{}
	remote.version.Store("202612251240")
	lists.fetch = remote.fetch
	return lists, remote
}

// startApp returns the connection of an app that runs until quit or the end of the test.
func startApp(t *testing.T) (app context.Context, quit context.CancelFunc) {
	t.Helper()
	app, quit = context.WithCancel(context.Background())
	t.Cleanup(quit)
	return app, quit
}

// Days pass in no time in the tests below: synctest brings the clock.
func TestDailyUpdate(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		lists, remote := newDailyBlockLists(t)
		app, _ := startApp(t)
		if result := lists.SetDaily(app, true); !result.Changed || result.Status.Version != "202612251240" {
			t.Fatalf("at the start: %+v", result)
		}

		remote.version.Store("202612261240")
		time.Sleep(20 * time.Hour)
		if remote.asked.Load() != 1 {
			t.Error("asked again within a day")
		}
		time.Sleep(5 * time.Hour)
		if status := lists.Status(); status.Version != "202612261240" || remote.asked.Load() != 2 {
			t.Errorf("a day later: %+v, asked %d times", status, remote.asked.Load())
		}
		// The same list again: checked, not replaced.
		updated := lists.Status().UpdatedAt.Time
		time.Sleep(25 * time.Hour)
		if status := lists.Status(); !status.UpdatedAt.Equal(updated) || !status.CheckedAt.After(updated) {
			t.Errorf("nothing new: %+v", status)
		}
	})
}

// The service starts with the PC and runs on after Quit; neither updates the list.
func TestNoDailyUpdateWithoutTheApp(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		supervisor, _, _, _, _, env := newTestSupervisor(t)
		install(t, env, "installed", "202609150000")
		remote := &server{}
		remote.version.Store("202612251240")
		supervisor.blockLists.fetch = remote.fetch
		supervisor.blockLists.deps.Processes = &compiler{}
		supervisor.Bootstrap(context.Background())
		time.Sleep(72 * time.Hour)
		if remote.asked.Load() != 0 {
			t.Error("asked before the app was started")
		}

		app, quit := startApp(t)
		supervisor.SetBlockListDaily(app, core.BlockListDaily{Enabled: true})
		quit()
		remote.version.Store("202612261240")
		time.Sleep(72 * time.Hour)
		if status := supervisor.GetBlockList(context.Background()); status.Version != "202612251240" || remote.asked.Load() != 1 {
			t.Errorf("after the app quit: %+v, asked %d times", status, remote.asked.Load())
		}

		// The next start of the app makes up for it.
		app, _ = startApp(t)
		if result := supervisor.SetBlockListDaily(app, core.BlockListDaily{Enabled: true}); result.Status.Version != "202612261240" {
			t.Errorf("started again: %+v", result)
		}
	})
}

// A lost connection ends after the new one has begun: the update goes on, and only once.
func TestDailyUpdateWhenTheAppReconnects(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		lists, remote := newDailyBlockLists(t)
		before, lost := startApp(t)
		lists.SetDaily(before, true)
		after, _ := startApp(t)
		lists.SetDaily(after, true)
		lost()
		time.Sleep(25 * time.Hour)
		if remote.asked.Load() != 2 {
			t.Errorf("asked %d times", remote.asked.Load())
		}
	})
}

func TestDailyUpdateRetriesWithoutInternet(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		lists, remote := newDailyBlockLists(t)
		failures := countFailures(lists.hub)
		remote.offline.Store(true)
		app, _ := startApp(t)
		result := lists.SetDaily(app, true)
		if !strings.Contains(result.Error, "no such host") || result.Status.Version != "202609150000" {
			t.Fatalf("offline: %+v", result)
		}
		// The network may come up a moment after the app: the second attempt is soon.
		time.Sleep(2 * time.Minute)
		if remote.asked.Load() != 2 {
			t.Errorf("asked %d times in the first minutes", remote.asked.Load())
		}
		time.Sleep(3 * time.Hour)
		if status := lists.Status(); status.CheckedAt != nil || contents(t, lists.Path()) != "installed" || remote.asked.Load() != 5 {
			t.Errorf("still offline: %+v, asked %d times", status, remote.asked.Load())
		}
		if failures.Load() != 1 {
			t.Errorf("the same failure was logged %d times", failures.Load())
		}

		remote.offline.Store(false)
		time.Sleep(time.Hour)
		if status := lists.Status(); status.Version != "202612251240" {
			t.Errorf("back online: %+v", status)
		}
	})
}

func countFailures(hub *Hub) *atomic.Int32 {
	count := &atomic.Int32{}
	hub.Mirror = func(line core.LogLine) {
		if strings.Contains(line.Message, "block list update failed") {
			count.Add(1)
		}
	}
	return count
}

func TestDailyUpdateObeysTheSwitch(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		lists, remote := newDailyBlockLists(t)
		app, _ := startApp(t)
		if result := lists.SetDaily(app, false); result.Changed || !result.Status.Available {
			t.Errorf("off from the start: %+v", result)
		}
		time.Sleep(48 * time.Hour)
		if remote.asked.Load() != 0 {
			t.Fatal("asked while switched off")
		}
		if result := lists.SetDaily(app, true); !result.Changed || remote.asked.Load() != 1 {
			t.Fatalf("switched on: %+v", result)
		}
		if result := lists.SetDaily(app, false); result.Changed || !result.Status.Available {
			t.Fatalf("switched off: %+v", result)
		}
		time.Sleep(48 * time.Hour)
		if remote.asked.Load() != 1 {
			t.Error("asked after it was switched off again")
		}
		// Update now works all the same.
		if result := lists.Update(app); result.Error != "" || remote.asked.Load() != 2 {
			t.Errorf("by hand: %+v", result)
		}
	})
}

// slow holds every download until the test lets it go.
func slow(lists *BlockLists, remote *server) (started, release chan struct{}) {
	started, release = make(chan struct{}, 8), make(chan struct{})
	lists.fetch = func(ctx context.Context) ([]byte, error) {
		started <- struct{}{}
		select {
		case <-release:
			return remote.fetch(ctx)
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	return started, release
}

// Quitting ends a download that runs, and quietly.
func TestQuitDuringTheDailyUpdate(t *testing.T) {
	lists, remote := newDailyBlockLists(t)
	failures := countFailures(lists.hub)
	started, _ := slow(lists, remote)
	app, quit := startApp(t)
	result := make(chan core.BlockListUpdateResult)
	go func() { result <- lists.SetDaily(app, true) }()
	<-started
	quit()
	if got := <-result; got.Error != "" || got.Changed || got.Status.Version != "202609150000" {
		t.Errorf("%+v", got)
	}
	if failures.Load() != 0 {
		t.Error("logged as a failure")
	}
	if left, _ := filepath.Glob(lists.Path() + ".*"); len(left) != 0 {
		t.Errorf("left behind: %v", left)
	}
}

// Switching the daily update off ends its download; Update now, which waits for it, runs.
func TestUpdateNowDuringTheDailyUpdate(t *testing.T) {
	lists, remote := newDailyBlockLists(t)
	started, release := slow(lists, remote)
	app, _ := startApp(t)
	var wait sync.WaitGroup
	var daily, now core.BlockListUpdateResult
	wait.Go(func() { daily = lists.SetDaily(app, true) })
	<-started
	wait.Go(func() { now = lists.Update(app) })
	time.Sleep(20 * time.Millisecond)
	if len(started) != 0 {
		t.Error("two downloads at once")
	}
	if result := lists.SetDaily(app, false); result.Error != "" || result.Changed {
		t.Errorf("switched off: %+v", result)
	}
	<-started
	close(release)
	wait.Wait()
	if daily.Error != "" || daily.Changed {
		t.Errorf("daily: %+v", daily)
	}
	if now.Error != "" || !now.Changed || now.Status.Version != "202612251240" || remote.asked.Load() != 1 {
		t.Errorf("by hand: %+v, asked %d times", now, remote.asked.Load())
	}
}

// Turn Off cleans up run\ and leaves the update alone, which goes on while Off.
func TestTurnOffDuringTheDailyUpdate(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		supervisor, _, _, _, _, env := newTestSupervisor(t)
		install(t, env, "installed", "202609150000")
		lists := supervisor.blockLists
		lists.deps.Processes = &compiler{after: func() { supervisor.Stop(context.Background()) }}
		remote := &server{}
		remote.version.Store("202612251240")
		lists.fetch = remote.fetch
		app, _ := startApp(t)

		result := supervisor.SetBlockListDaily(app, core.BlockListDaily{Enabled: true})
		if result.Error != "" || !result.Changed {
			t.Errorf("%+v", result)
		}
		remote.version.Store("202612261240")
		time.Sleep(25 * time.Hour)
		if status := lists.Status(); status.Version != "202612261240" {
			t.Errorf("while Off: %+v", status)
		}
	})
}
