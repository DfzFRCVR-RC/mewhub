package updater

// PackCompat specifies compatibility requirements between a WorkPack and the
// MewHub mobile app / wire protocol.
type PackCompat struct {
	MinAppVersion   string `json:"min_app_version"`
	ProtocolVersion int    `json:"protocol_version"`
	SchemaVersion   int    `json:"schema_version"`
}

// PackArtifact describes a platform-specific WorkPack tarball.
type PackArtifact struct {
	URL    string `json:"url"`
	SHA256 string `json:"sha256"`
	Size   int64  `json:"size"`
}

// PackManifest is the signed workpack-manifest.json published alongside GitHub
// Releases and work-v* hotfix releases.
type PackManifest struct {
	ManifestVersion int                     `json:"manifest_version"`
	PackVersion     string                  `json:"pack_version"`
	PackSerial      int64                   `json:"pack_serial"`
	Channel         string                  `json:"channel"`
	ReleasedAt      string                  `json:"released_at"`
	ExpiresAt       string                  `json:"expires_at"`
	KeyID           string                  `json:"key_id"`
	CodexVersion    string                  `json:"codex_version,omitempty"`
	Compat          PackCompat              `json:"compat"`
	Artifacts       map[string]PackArtifact `json:"artifacts"`
}

// PackStatus describes the installed WorkPack state, trial status, and update
// availability reported to the mobile client and mewhubctl.
type PackStatus struct {
	CurrentVersion   string `json:"current_version"`
	PreviousVersion  string `json:"previous_version"`
	CodexVersion     string `json:"codex_version"`
	Channel          string `json:"channel"`
	PackSerial       int64  `json:"pack_serial"`
	ProtocolVersion  int    `json:"protocol_version"`
	State            string `json:"state"`
	Tentative        bool   `json:"tentative"`
	AvailableVersion string `json:"available_version"`
	LastError        string `json:"last_error"`
}

// ProgressEvent is emitted to onProgress during download, verification,
// extraction, draining, switching, and completion/failure.
type ProgressEvent struct {
	Stage    string  `json:"stage"`
	Progress float64 `json:"progress"`
	Message  string  `json:"message"`
	Version  string  `json:"version"`
	Error    string  `json:"error,omitempty"`
}

// BadVersionEntry records a release version blacklisted after failing the
// TENTATIVE trial period.
type BadVersionEntry struct {
	Version   string `json:"version"`
	Reason    string `json:"reason"`
	RecordedAt int64 `json:"recorded_at"`
}

type embeddedPackMeta struct {
	PackVersion  string `json:"pack_version"`
	PackSerial   int64  `json:"pack_serial"`
	CodexVersion string `json:"codex_version"`
}

type persistedUpdaterState struct {
	CurrentVersion   string `json:"current_version"`
	PreviousVersion  string `json:"previous_version"`
	CodexVersion     string `json:"codex_version"`
	Channel          string `json:"channel"`
	PackSerial       int64  `json:"pack_serial"`
	ProtocolVersion  int    `json:"protocol_version"`
	State            string `json:"state"`
	Tentative        bool   `json:"tentative"`
	TentativeCrashes int    `json:"tentative_crashes"`
	AvailableVersion string `json:"available_version"`
	LastError        string `json:"last_error"`
	UpdatedAt        int64  `json:"updated_at"`
}
