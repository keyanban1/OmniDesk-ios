package tsadapter

import (
	"context"
	"net"

	forwarder "me.wsen.scrcpy-tsnet/lib"
	"me.wsen.scrcpy-tsnet/pve/applog"
)

// Dialer abstracts dialing over Tailscale so the PVE router/proxy can be unit tested
// without bringing up a live Tailscale control plane connection.
type Dialer interface {
	DialContext(ctx context.Context, network, address string) (net.Conn, error)
	IsRunning() bool
}

// StartConfig mirrors forwarder.UnifiedStartConfig for BridgeServer JSON decoding.
type StartConfig = forwarder.UnifiedStartConfig

// PeerInfo mirrors forwarder.UnifiedPeerInfo.
type PeerInfo = forwarder.UnifiedPeerInfo

// Status mirrors forwarder.UnifiedStatus.
type Status = forwarder.UnifiedStatus

// Controller is the Tailscale lifecycle & dialer contract consumed by BridgeServer.
type Controller interface {
	Dialer
	Start(cfg StartConfig) error
	Stop() error
	Logout(ctx context.Context) error
	Status(ctx context.Context) Status
	EnsureOnline(ctx context.Context) Status
	EnsureOnlineWithOptions(ctx context.Context, forceReconnectIfIdle bool) Status
	IsStarting() bool
	WaitUntilRunning(ctx context.Context) bool
}

// SharedController binds NodePilot's BridgeServer directly to LinkDesk's singleton
// TSNetForwarder so the entire OmniDesk app runs exactly ONE embedded tsnet.Server.
type SharedController struct {
	fwd      *forwarder.TSNetForwarder
	stateDir string
	logger   *applog.Logger
}

// NewSharedController wraps the global TSNetForwarder singleton with optional stateDir & logger.
func NewSharedController(stateDir string, logger *applog.Logger) *SharedController {
	return NewSharedControllerWithForwarder(forwarder.GetInstance(), stateDir, logger)
}

// NewSharedControllerWithForwarder wraps a specific TSNetForwarder (useful for isolated unit tests).
func NewSharedControllerWithForwarder(fwd *forwarder.TSNetForwarder, stateDir string, logger *applog.Logger) *SharedController {
	if stateDir != "" {
		_ = fwd.TsnetUpdateStateDir(stateDir)
	}
	if logger != nil {
		fwd.SetLogSink(logger.TsnetLogf)
	}
	return &SharedController{
		fwd:      fwd,
		stateDir: stateDir,
		logger:   logger,
	}
}

func (c *SharedController) Start(cfg StartConfig) error {
	if cfg.StateDir == "" && c.stateDir != "" {
		cfg.StateDir = c.stateDir
	}
	if c.logger != nil {
		c.logger.Info("tsnet", "starting shared tsnet node hostname=%s controlUrl=%q hasAuthKey=%v",
			cfg.Hostname, cfg.ControlURL, cfg.AuthKey != "")
	}
	return c.fwd.StartUnified(cfg)
}

func (c *SharedController) Stop() error {
	if c.logger != nil {
		c.logger.Info("tsnet", "stopping shared tsnet node")
	}
	return c.fwd.StopUnified()
}

func (c *SharedController) Logout(ctx context.Context) error {
	if c.logger != nil {
		c.logger.Info("tsnet", "logging out shared tsnet node and clearing state")
	}
	return c.fwd.LogoutUnified(ctx)
}

func (c *SharedController) Status(ctx context.Context) Status {
	return c.fwd.UnifiedStatus(ctx)
}

func (c *SharedController) EnsureOnline(ctx context.Context) Status {
	return c.fwd.EnsureOnline(ctx)
}

func (c *SharedController) EnsureOnlineWithOptions(ctx context.Context, forceReconnectIfIdle bool) Status {
	return c.fwd.EnsureOnlineWithOptions(ctx, forceReconnectIfIdle)
}

func (c *SharedController) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	return c.fwd.DialContext(ctx, network, address)
}

func (c *SharedController) IsRunning() bool {
	return c.fwd.IsRunning()
}

func (c *SharedController) IsStarting() bool {
	return c.fwd.IsStarting()
}

func (c *SharedController) WaitUntilRunning(ctx context.Context) bool {
	return c.fwd.WaitUntilRunning(ctx)
}
