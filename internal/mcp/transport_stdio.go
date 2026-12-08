package mcp

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os/exec"
	"sync"
	"sync/atomic"
	"time"
)

// upstreamReceiver 接收来自上游传输层的原始 JSON-RPC 消息或断开中断事件。
type upstreamReceiver interface {
	Receive(ctx context.Context, msg []byte) error
	Interrupt(err error)
}

// upstreamTransport 抽象三种上游 MCP 传输协议（stdio / streamable_http / sse）。
type upstreamTransport interface {
	Start(ctx context.Context) error
	Send(ctx context.Context, msg []byte) error
	SetReceiver(r upstreamReceiver)
	Close() error
	IsClosed() bool
	PID() int
}

// stdioTransportConfig 描述本地 stdio 子进程传输参数。
type stdioTransportConfig struct {
	ServiceID string
	Command   string
	Args      []string
	Env       map[string]string
	Cwd       string
	StopGrace time.Duration
	Logs      *ServiceLogStore
	Proxy     ResolvedProxy
}

type stdioClientTransport struct {
	cfg      stdioTransportConfig
	mu       sync.Mutex
	writeMu  sync.Mutex
	receiver upstreamReceiver

	cmd       *exec.Cmd
	proc      *procHandle
	stdin     io.WriteCloser
	stdout    io.ReadCloser
	stderr    io.ReadCloser
	waitDone  chan struct{}
	cancel    context.CancelFunc
	closed    atomic.Bool
	closeOnce sync.Once
	wg        sync.WaitGroup
}

func newStdioClientTransport(cfg stdioTransportConfig) *stdioClientTransport {
	if cfg.StopGrace <= 0 {
		cfg.StopGrace = time.Duration(apitypesDefaultStopGraceSec) * time.Second
	}
	return &stdioClientTransport{
		cfg:      cfg,
		waitDone: make(chan struct{}),
	}
}

const apitypesDefaultStopGraceSec = 5

func (t *stdioClientTransport) SetReceiver(r upstreamReceiver) {
	t.mu.Lock()
	t.receiver = r
	t.mu.Unlock()
}

func (t *stdioClientTransport) Start(_ context.Context) error {
	finalCmd, finalArgs, err := buildPlatformCommand(t.cfg.Command, t.cfg.Args)
	if err != nil {
		return err
	}
	cmd := exec.Command(finalCmd, finalArgs...)
	if t.cfg.Cwd != "" {
		cmd.Dir = t.cfg.Cwd
	}
	cmd.Env = MergeProcessEnvWithProxy(t.cfg.Proxy, t.cfg.Env)
	configureProcAttr(cmd)

	stdin, err := cmd.StdinPipe()
	if err != nil {
		return fmt.Errorf("stdio stdin pipe: %w", err)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		_ = stdin.Close()
		return fmt.Errorf("stdio stdout pipe: %w", err)
	}
	stderr, err := cmd.StderrPipe()
	if err != nil {
		_ = stdin.Close()
		return fmt.Errorf("stdio stderr pipe: %w", err)
	}

	if err := cmd.Start(); err != nil {
		_ = stdin.Close()
		return fmt.Errorf("start stdio command %q: %w", finalCmd, err)
	}

	proc, _ := attachProcessControl(cmd)
	runCtx, cancel := context.WithCancel(context.Background())

	t.mu.Lock()
	t.cmd = cmd
	t.proc = proc
	t.stdin = stdin
	t.stdout = stdout
	t.stderr = stderr
	t.cancel = cancel
	t.mu.Unlock()

	if t.cfg.Logs != nil {
		t.cfg.Logs.Push(t.cfg.ServiceID, "lifecycle", fmt.Sprintf("stdio started pid=%d", cmd.Process.Pid))
	}

	t.wg.Add(3)
	go func() {
		defer t.wg.Done()
		t.readStdoutLoop(runCtx, stdout)
	}()
	go func() {
		defer t.wg.Done()
		t.readStderrLoop(stderr)
	}()
	go func() {
		defer t.wg.Done()
		waitErr := cmd.Wait()
		t.closed.Store(true)
		close(t.waitDone)
		proc.closeHandle()
		t.mu.Lock()
		rec := t.receiver
		t.mu.Unlock()
		if rec != nil {
			if waitErr != nil {
				rec.Interrupt(fmt.Errorf("stdio process exited: %w", waitErr))
			} else {
				rec.Interrupt(io.EOF)
			}
		}
		if t.cfg.Logs != nil {
			if waitErr != nil {
				t.cfg.Logs.Push(t.cfg.ServiceID, "lifecycle", fmt.Sprintf("stdio exited: %v", waitErr))
			} else {
				t.cfg.Logs.Push(t.cfg.ServiceID, "lifecycle", "stdio exited cleanly")
			}
		}
	}()

	return nil
}

func (t *stdioClientTransport) readStdoutLoop(ctx context.Context, r io.Reader) {
	br := bufio.NewReaderSize(r, 64*1024)
	for {
		line, err := br.ReadBytes('\n')
		if len(line) > 0 {
			trimmed := bytes.TrimSpace(line)
			if len(trimmed) > 0 {
				t.mu.Lock()
				rec := t.receiver
				t.mu.Unlock()
				if rec != nil {
					_ = rec.Receive(ctx, trimmed)
				}
			}
		}
		if err != nil {
			if !errors.Is(err, io.EOF) && !errors.Is(err, io.ErrClosedPipe) {
				t.mu.Lock()
				rec := t.receiver
				t.mu.Unlock()
				if rec != nil {
					rec.Interrupt(fmt.Errorf("stdio stdout read: %w", err))
				}
			}
			return
		}
	}
}

func (t *stdioClientTransport) readStderrLoop(r io.Reader) {
	br := bufio.NewReaderSize(r, 32*1024)
	for {
		line, err := br.ReadString('\n')
		if len(line) > 0 && t.cfg.Logs != nil {
			t.cfg.Logs.Push(t.cfg.ServiceID, "stderr", line)
		}
		if err != nil {
			return
		}
	}
}

func (t *stdioClientTransport) Send(_ context.Context, msg []byte) error {
	if t.closed.Load() {
		return errors.New("stdio transport closed")
	}
	t.writeMu.Lock()
	defer t.writeMu.Unlock()
	t.mu.Lock()
	w := t.stdin
	t.mu.Unlock()
	if w == nil {
		return errors.New("stdio transport not started")
	}
	payload := make([]byte, len(msg)+1)
	copy(payload, msg)
	payload[len(msg)] = '\n'
	_, err := w.Write(payload)
	return err
}

func (t *stdioClientTransport) Close() error {
	t.closeOnce.Do(func() {
		t.closed.Store(true)
		t.mu.Lock()
		cancel := t.cancel
		proc := t.proc
		stdin := t.stdin
		t.mu.Unlock()

		if cancel != nil {
			cancel()
		}
		gracefulStopProc(proc, stdin, t.waitDone, t.cfg.StopGrace)
		t.wg.Wait()
	})
	return nil
}

func (t *stdioClientTransport) IsClosed() bool {
	return t.closed.Load()
}

func (t *stdioClientTransport) PID() int {
	t.mu.Lock()
	proc := t.proc
	t.mu.Unlock()
	if proc == nil || t.closed.Load() {
		return 0
	}
	return proc.PID()
}
