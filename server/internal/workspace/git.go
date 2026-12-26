package workspace

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
)

const ShadowRefPrefix = "refs/mewhub/turns/"

// GitFileStatus represents one changed file from git status.
type GitFileStatus struct {
	Path      string `json:"path"`
	IndexCode string `json:"index_code"`
	WorkCode  string `json:"work_code"`
	Status    string `json:"status"` // modified | added | deleted | renamed | untracked
}

// GitStatusResult summarizes repository branch and dirty files.
type GitStatusResult struct {
	IsGitRepo bool            `json:"is_git_repo"`
	Branch    string          `json:"branch"`
	HeadSHA   string          `json:"head_sha,omitempty"`
	Clean     bool            `json:"clean"`
	Files     []GitFileStatus `json:"files"`
}

// DiffHunk is a parsed unified diff hunk supporting per-hunk revert.
type DiffHunk struct {
	Index    int      `json:"index"`
	Header   string   `json:"header"`
	OldStart int      `json:"old_start"`
	OldLines int      `json:"old_lines"`
	NewStart int      `json:"new_start"`
	NewLines int      `json:"new_lines"`
	Lines    []string `json:"lines"`
}

// DiffFile represents the diff of a single file.
type DiffFile struct {
	Path       string     `json:"path"`
	OldPath    string     `json:"old_path,omitempty"`
	Status     string     `json:"status"`
	Additions  int        `json:"additions"`
	Deletions  int        `json:"deletions"`
	Binary     bool       `json:"binary"`
	FileHeader []string   `json:"-"`
	Hunks      []DiffHunk `json:"hunks"`
	RawPatch   string     `json:"raw_patch,omitempty"`
}

// GitDiffResult holds parsed file diffs and the raw unified diff.
type GitDiffResult struct {
	Files   []DiffFile `json:"files"`
	RawDiff string     `json:"raw_diff"`
}

// ShadowCheckpoint represents an invisible Git snapshot stored under refs/mewhub/turns/<turn_id>.
type ShadowCheckpoint struct {
	TurnID  string `json:"turn_id"`
	RefName string `json:"ref_name"`
	TreeOID string `json:"tree_oid"`
}

// GitStatus inspects repository branch and working tree status.
func GitStatus(ctx context.Context, root string) (*GitStatusResult, error) {
	if _, err := runGit(ctx, root, nil, nil, "rev-parse", "--is-inside-work-tree"); err != nil {
		return &GitStatusResult{IsGitRepo: false, Clean: true, Files: []GitFileStatus{}}, nil
	}

	out, err := runGit(ctx, root, nil, nil, "status", "--porcelain=v1", "-b")
	if err != nil {
		return nil, err
	}
	headOut, _ := runGit(ctx, root, nil, nil, "rev-parse", "--short", "HEAD")

	res := &GitStatusResult{
		IsGitRepo: true,
		HeadSHA:   strings.TrimSpace(headOut),
		Files:     []GitFileStatus{},
	}

	lines := strings.Split(strings.TrimRight(out, "\n"), "\n")
	for _, line := range lines {
		if line == "" {
			continue
		}
		if strings.HasPrefix(line, "## ") {
			b := strings.TrimPrefix(line, "## ")
			if idx := strings.Index(b, "..."); idx >= 0 {
				b = b[:idx]
			}
			res.Branch = strings.TrimSpace(b)
			continue
		}
		if len(line) < 4 {
			continue
		}
		x := string(line[0])
		y := string(line[1])
		p := strings.TrimSpace(line[3:])
		if idx := strings.Index(p, " -> "); idx >= 0 {
			p = p[idx+4:]
		}
		status := "modified"
		switch {
		case x == "?" && y == "?":
			status = "untracked"
		case x == "A" || y == "A":
			status = "added"
		case x == "D" || y == "D":
			status = "deleted"
		case x == "R" || y == "R":
			status = "renamed"
		}
		res.Files = append(res.Files, GitFileStatus{
			Path:      p,
			IndexCode: x,
			WorkCode:  y,
			Status:    status,
		})
	}
	res.Clean = len(res.Files) == 0
	return res, nil
}

// GitDiff returns parsed unified diffs against HEAD (or unstaged working tree if HEAD does not exist).
func GitDiff(ctx context.Context, root, filePath string) (*GitDiffResult, error) {
	args := []string{"diff", "--no-color", "--unified=3"}
	if _, err := runGit(ctx, root, nil, nil, "rev-parse", "--verify", "HEAD"); err == nil {
		args = append(args, "HEAD")
	}
	if strings.TrimSpace(filePath) != "" {
		if _, err := ResolveBeneath(root, filePath); err != nil {
			return nil, err
		}
		args = append(args, "--", filepath.ToSlash(filePath))
	}
	raw, err := runGit(ctx, root, nil, nil, args...)
	if err != nil {
		return nil, err
	}
	files := ParseUnifiedDiff(raw)
	return &GitDiffResult{
		Files:   files,
		RawDiff: raw,
	}, nil
}

// GitLog returns recent commit summaries.
func GitLog(ctx context.Context, root string, limit int) ([]map[string]string, error) {
	if limit <= 0 {
		limit = 20
	}
	out, err := runGit(ctx, root, nil, nil, "log", fmt.Sprintf("-n%d", limit), "--pretty=format:%H\t%h\t%an\t%at\t%s")
	if err != nil {
		return []map[string]string{}, nil
	}
	var res []map[string]string
	for _, line := range strings.Split(strings.TrimSpace(out), "\n") {
		if line == "" {
			continue
		}
		parts := strings.SplitN(line, "\t", 5)
		if len(parts) < 5 {
			continue
		}
		res = append(res, map[string]string{
			"sha":     parts[0],
			"short":   parts[1],
			"author":  parts[2],
			"ts":      parts[3],
			"subject": parts[4],
		})
	}
	return res, nil
}

var hunkHeaderRe = regexp.MustCompile(`^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@`)

// ParseUnifiedDiff parses git unified diff output into structured DiffFile and DiffHunk objects.
func ParseUnifiedDiff(raw string) []DiffFile {
	if strings.TrimSpace(raw) == "" {
		return []DiffFile{}
	}
	var files []DiffFile
	var curFile *DiffFile
	var curHunk *DiffHunk
	var rawBuf strings.Builder

	flushHunk := func() {
		if curFile != nil && curHunk != nil {
			curFile.Hunks = append(curFile.Hunks, *curHunk)
			curHunk = nil
		}
	}
	flushFile := func() {
		flushHunk()
		if curFile != nil {
			curFile.RawPatch = rawBuf.String()
			files = append(files, *curFile)
			curFile = nil
			rawBuf.Reset()
		}
	}

	for _, line := range strings.Split(raw, "\n") {
		if strings.HasPrefix(line, "diff --git ") {
			flushFile()
			curFile = &DiffFile{Status: "modified", Hunks: []DiffHunk{}}
			curFile.FileHeader = append(curFile.FileHeader, line)
			rawBuf.WriteString(line + "\n")
			continue
		}
		if curFile == nil {
			continue
		}
		rawBuf.WriteString(line + "\n")

		if curHunk == nil && !strings.HasPrefix(line, "@@ ") {
			curFile.FileHeader = append(curFile.FileHeader, line)
			switch {
			case strings.HasPrefix(line, "new file mode"):
				curFile.Status = "added"
			case strings.HasPrefix(line, "deleted file mode"):
				curFile.Status = "deleted"
			case strings.HasPrefix(line, "Binary files "):
				curFile.Binary = true
			case strings.HasPrefix(line, "--- a/"):
				curFile.OldPath = strings.TrimPrefix(line, "--- a/")
			case strings.HasPrefix(line, "+++ b/"):
				curFile.Path = strings.TrimPrefix(line, "+++ b/")
			case strings.HasPrefix(line, "+++ /dev/null"):
				if curFile.Path == "" {
					curFile.Path = curFile.OldPath
				}
			}
			continue
		}

		if strings.HasPrefix(line, "@@ ") {
			flushHunk()
			h := DiffHunk{
				Index:  len(curFile.Hunks),
				Header: line,
			}
			if m := hunkHeaderRe.FindStringSubmatch(line); len(m) == 5 {
				h.OldStart, _ = strconv.Atoi(m[1])
				if m[2] == "" {
					h.OldLines = 1
				} else {
					h.OldLines, _ = strconv.Atoi(m[2])
				}
				h.NewStart, _ = strconv.Atoi(m[3])
				if m[4] == "" {
					h.NewLines = 1
				} else {
					h.NewLines, _ = strconv.Atoi(m[4])
				}
			}
			curHunk = &h
			continue
		}

		if curHunk != nil {
			curHunk.Lines = append(curHunk.Lines, line)
			if strings.HasPrefix(line, "+") && !strings.HasPrefix(line, "+++") {
				curFile.Additions++
			} else if strings.HasPrefix(line, "-") && !strings.HasPrefix(line, "---") {
				curFile.Deletions++
			}
		}
	}
	flushFile()
	return files
}

// RevertHunk reverses a single hunk (0-indexed) in filePath using git apply -R.
func RevertHunk(ctx context.Context, root, filePath string, hunkIndex int) error {
	if _, err := ResolveBeneath(root, filePath); err != nil {
		return err
	}
	// Diff working tree against index/HEAD for this file.
	raw, err := runGit(ctx, root, nil, nil, "diff", "--no-color", "--unified=3", "--", filepath.ToSlash(filePath))
	if err != nil {
		return err
	}
	files := ParseUnifiedDiff(raw)
	if len(files) == 0 {
		return errors.New("no unstaged diff hunks found for file")
	}
	df := files[0]
	if hunkIndex < 0 || hunkIndex >= len(df.Hunks) {
		return fmt.Errorf("hunk index %d out of range (0..%d)", hunkIndex, len(df.Hunks)-1)
	}
	hunk := df.Hunks[hunkIndex]

	var patch strings.Builder
	for _, hdr := range df.FileHeader {
		patch.WriteString(hdr)
		patch.WriteByte('\n')
	}
	patch.WriteString(hunk.Header)
	patch.WriteByte('\n')
	for _, l := range hunk.Lines {
		patch.WriteString(l)
		patch.WriteByte('\n')
	}

	_, err = runGit(ctx, root, nil, strings.NewReader(patch.String()), "apply", "-R", "--unidiff-zero", "-")
	return err
}

// CreateShadowCheckpoint captures the ENTIRE current working tree (tracked + untracked, honoring .gitignore)
// into a hidden Git tree ref refs/mewhub/turns/<turnID> using an isolated temporary GIT_INDEX_FILE.
// It NEVER modifies .git/index, HEAD, or real commit history.
func CreateShadowCheckpoint(ctx context.Context, root, turnID string) (*ShadowCheckpoint, error) {
	if err := validateTurnID(turnID); err != nil {
		return nil, err
	}
	gitDirOut, err := runGit(ctx, root, nil, nil, "rev-parse", "--git-dir")
	if err != nil {
		return nil, fmt.Errorf("not a git repository: %w", err)
	}
	gitDir := strings.TrimSpace(gitDirOut)
	if !filepath.IsAbs(gitDir) {
		gitDir = filepath.Join(root, gitDir)
	}

	// Create temporary index path outside .git/index so real staging is 100% untouched.
	tmpFile, err := os.CreateTemp("", "mewhub-shadow-idx-*")
	if err != nil {
		return nil, fmt.Errorf("create temp git index: %w", err)
	}
	tmpIdxPath := tmpFile.Name()
	_ = tmpFile.Close()
	defer os.Remove(tmpIdxPath)

	// Seed temp index from existing .git/index if present; otherwise remove empty file so git initializes it cleanly.
	realIdx := filepath.Join(gitDir, "index")
	if src, err := os.Open(realIdx); err == nil {
		dst, derr := os.OpenFile(tmpIdxPath, os.O_WRONLY|os.O_TRUNC, 0o600)
		if derr == nil {
			_, _ = io.Copy(dst, src)
			_ = dst.Close()
		}
		_ = src.Close()
	} else {
		_ = os.Remove(tmpIdxPath)
	}

	env := []string{"GIT_INDEX_FILE=" + tmpIdxPath}

	// Stage all working tree files into the TEMPORARY index only.
	if _, err := runGit(ctx, root, env, nil, "add", "-A"); err != nil {
		return nil, fmt.Errorf("shadow git add -A: %w", err)
	}
	treeOut, err := runGit(ctx, root, env, nil, "write-tree")
	if err != nil {
		return nil, fmt.Errorf("shadow git write-tree: %w", err)
	}
	treeOID := strings.TrimSpace(treeOut)
	refName := ShadowRefPrefix + turnID

	if _, err := runGit(ctx, root, nil, nil, "update-ref", refName, treeOID); err != nil {
		return nil, fmt.Errorf("shadow git update-ref %s: %w", refName, err)
	}

	return &ShadowCheckpoint{
		TurnID:  turnID,
		RefName: refName,
		TreeOID: treeOID,
	}, nil
}

// ListShadowCheckpoints lists all refs/mewhub/turns/* checkpoints in the repo.
func ListShadowCheckpoints(ctx context.Context, root string) ([]ShadowCheckpoint, error) {
	out, err := runGit(ctx, root, nil, nil, "for-each-ref", "--format=%(refname) %(objectname)", ShadowRefPrefix)
	if err != nil {
		return []ShadowCheckpoint{}, nil
	}
	var list []ShadowCheckpoint
	for _, line := range strings.Split(strings.TrimSpace(out), "\n") {
		if line == "" {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) < 2 {
			continue
		}
		refName := fields[0]
		list = append(list, ShadowCheckpoint{
			TurnID:  strings.TrimPrefix(refName, ShadowRefPrefix),
			RefName: refName,
			TreeOID: fields[1],
		})
	}
	return list, nil
}

// RollbackShadowCheckpoint restores the working directory cleanly to the exact snapshot saved in
// refs/mewhub/turns/<turnID>, removing files added after the snapshot without touching HEAD or real commits.
func RollbackShadowCheckpoint(ctx context.Context, root, turnID string) error {
	if err := validateTurnID(turnID); err != nil {
		return err
	}
	refName := ShadowRefPrefix + turnID
	treeOut, err := runGit(ctx, root, nil, nil, "rev-parse", "--verify", refName+"^{tree}")
	if err != nil {
		return fmt.Errorf("shadow checkpoint %s not found: %w", turnID, err)
	}
	treeOID := strings.TrimSpace(treeOut)

	// 1. Collect paths currently tracked or untracked (non-ignored) in working tree.
	curFilesOut, err := runGit(ctx, root, nil, nil, "ls-files", "--cached", "--others", "--exclude-standard")
	if err != nil {
		return fmt.Errorf("list current files: %w", err)
	}
	// 2. Collect paths that exist in the snapshot tree.
	snapFilesOut, err := runGit(ctx, root, nil, nil, "ls-tree", "-r", "--name-only", treeOID)
	if err != nil {
		return fmt.Errorf("list snapshot tree files: %w", err)
	}

	snapSet := map[string]struct{}{}
	for _, f := range strings.Split(snapFilesOut, "\n") {
		if s := strings.TrimSpace(f); s != "" {
			snapSet[s] = struct{}{}
		}
	}

	// Remove files that were created after the checkpoint.
	for _, f := range strings.Split(curFilesOut, "\n") {
		s := strings.TrimSpace(f)
		if s == "" {
			continue
		}
		if _, keep := snapSet[s]; !keep {
			if target, err := ResolveBeneath(root, s); err == nil {
				_ = os.Remove(target)
			}
		}
	}

	// 3. Read snapshot tree into an isolated temporary index and checkout all files to working tree.
	tmpFile, err := os.CreateTemp("", "mewhub-restore-idx-*")
	if err != nil {
		return err
	}
	tmpIdxPath := tmpFile.Name()
	_ = tmpFile.Close()
	_ = os.Remove(tmpIdxPath)
	defer os.Remove(tmpIdxPath)

	env := []string{"GIT_INDEX_FILE=" + tmpIdxPath}
	if _, err := runGit(ctx, root, env, nil, "read-tree", treeOID); err != nil {
		return fmt.Errorf("shadow read-tree: %w", err)
	}
	if len(snapSet) > 0 {
		if _, err := runGit(ctx, root, env, nil, "checkout-index", "-a", "-f"); err != nil {
			return fmt.Errorf("shadow checkout-index: %w", err)
		}
	}
	return nil
}

// CreateWorktree creates an isolated git worktree for parallel session forks.
func CreateWorktree(ctx context.Context, repoRoot, worktreePath, branchName string) error {
	if err := os.MkdirAll(filepath.Dir(worktreePath), 0o755); err != nil {
		return err
	}
	_, err := runGit(ctx, repoRoot, nil, nil, "worktree", "add", "-b", branchName, worktreePath)
	return err
}

func validateTurnID(turnID string) error {
	if turnID == "" || len(turnID) > 128 {
		return errors.New("invalid turn_id")
	}
	for _, r := range turnID {
		if !((r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '_' || r == '.') {
			return fmt.Errorf("invalid character %q in turn_id", r)
		}
	}
	if strings.Contains(turnID, "..") {
		return errors.New("invalid turn_id sequence")
	}
	return nil
}

func runGit(ctx context.Context, root string, extraEnv []string, stdin io.Reader, args ...string) (string, error) {
	cmd := exec.CommandContext(ctx, "git", args...)
	cmd.Dir = root
	if len(extraEnv) > 0 {
		cmd.Env = append(os.Environ(), extraEnv...)
	}
	if stdin != nil {
		cmd.Stdin = stdin
	}
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		msg := strings.TrimSpace(stderr.String())
		if msg == "" {
			msg = err.Error()
		}
		return "", fmt.Errorf("git %s: %s", strings.Join(args, " "), msg)
	}
	return stdout.String(), nil
}
