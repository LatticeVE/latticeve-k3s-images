package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unsafe"
)

const (
	mmdsBase        = "http://169.254.169.254"
	kubeconfigPath  = "/etc/rancher/k3s/k3s.yaml"
	ext4IOCResizeFS = uintptr(0x40086610) // _IOW('f', 16, uint64)
	blkGetSize64    = uintptr(0x80081272) // _IOR(0x12, 114, uint64)
)

var (
	mmdsToken        string
	mmdsTokenExpires time.Time
	errMMDSNotFound  = errors.New("mmds key not found")
)

func main() {
	log.SetFlags(log.LstdFlags | log.Lmicroseconds)
	if len(os.Args) >= 2 && os.Args[1] == "--grow-rootfs" {
		mountPoint := "/"
		devPath := "/dev/vda"
		if len(os.Args) >= 3 && os.Args[2] != "" {
			mountPoint = os.Args[2]
		}
		if len(os.Args) >= 4 && os.Args[3] != "" {
			devPath = os.Args[3]
		}
		if err := growRootfs(mountPoint, devPath); err != nil {
			log.Fatalf("grow-rootfs failed: %v", err)
		}
		return
	}
	log.Println("latticeve-k3s-callback started")

	mmdsClient := &http.Client{Timeout: 5 * time.Second}

	role, err := waitMMDS(mmdsClient, "role", 120*time.Second)
	if err != nil {
		log.Fatalf("role unavailable: %v", err)
	}
	if role != "server" {
		log.Printf("role=%q does not post kubeconfig, exiting", role)
		return
	}

	deadline := time.Now().Add(30 * time.Minute)
	var callbackClient *http.Client
	for attempt := 1; time.Now().Before(deadline); attempt++ {
		callback, cbErr := mmds(mmdsClient, "callback")
		token, tokErr := mmds(mmdsClient, "callback_token")
		if cbErr != nil || tokErr != nil || callback == "" || token == "" {
			time.Sleep(2 * time.Second)
			continue
		}
		if err := validateCallbackURL(callback); err != nil {
			log.Fatalf("invalid callback URL: %v", err)
		}
		if callbackClient == nil {
			caPEM, caErr := mmds(mmdsClient, "controller_ca")
			if errors.Is(caErr, errMMDSNotFound) {
				log.Println("controller_ca not set in MMDS; using system CA bundle")
				client, err := newHTTPSClient("")
				if err != nil {
					log.Fatalf("initialize system HTTPS client: %v", err)
				}
				callbackClient = client
			} else if caErr != nil {
				time.Sleep(2 * time.Second)
				continue
			} else {
				client, err := newHTTPSClient(caPEM)
				if err != nil {
					log.Fatalf("invalid controller CA from MMDS: %v", err)
				}
				callbackClient = client
			}
		}
		kubeconfig, err := os.ReadFile(kubeconfigPath)
		if err != nil || len(bytes.TrimSpace(kubeconfig)) == 0 {
			time.Sleep(2 * time.Second)
			continue
		}
		if err := postKubeconfig(callbackClient, callback, token, kubeconfig); err != nil {
			log.Printf("attempt=%d post failed: %v", attempt, err)
			time.Sleep(2 * time.Second)
			continue
		}
		log.Printf("attempt=%d kubeconfig callback posted successfully", attempt)
		return
	}
	log.Fatal("timed out waiting to post kubeconfig")
}

func waitMMDS(client *http.Client, key string, timeout time.Duration) (string, error) {
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if val, err := mmds(client, key); err == nil && val != "" {
			return val, nil
		}
		time.Sleep(2 * time.Second)
	}
	return "", fmt.Errorf("timed out waiting for %s", key)
}

func mmds(client *http.Client, key string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, mmdsBase+"/"+key, nil)
	if err != nil {
		return "", err
	}
	if token := fetchMMDSToken(client); token != "" {
		req.Header.Set("X-metadata-token", token)
	}
	resp, err := client.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusNotFound {
		return "", errMMDSNotFound
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return "", fmt.Errorf("mmds %s returned %s", key, resp.Status)
	}
	b, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return "", err
	}
	raw := strings.TrimSpace(string(b))
	var decoded string
	if err := json.Unmarshal([]byte(raw), &decoded); err == nil {
		return decoded, nil
	}
	return strings.Trim(raw, `"`), nil
}

func fetchMMDSToken(client *http.Client) string {
	if mmdsToken != "" && time.Now().Before(mmdsTokenExpires) {
		return mmdsToken
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPut, mmdsBase+"/latest/api/token", nil)
	if err != nil {
		return ""
	}
	req.Header.Set("X-metadata-token-ttl-seconds", "21600")
	resp, err := client.Do(req)
	if err != nil {
		return ""
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return ""
	}
	b, err := io.ReadAll(io.LimitReader(resp.Body, 4096))
	if err != nil {
		return ""
	}
	token := strings.TrimSpace(string(b))
	if token != "" {
		mmdsToken = token
		mmdsTokenExpires = time.Now().Add(350 * time.Minute)
	}
	return token
}

func validateCallbackURL(raw string) error {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil {
		return fmt.Errorf("parse callback URL: %w", err)
	}
	if u.Scheme != "https" || u.Host == "" {
		return fmt.Errorf("callback URL must use https")
	}
	return nil
}

func newHTTPSClient(caPEM string) (*http.Client, error) {
	roots, err := x509.SystemCertPool()
	if err != nil || roots == nil {
		roots = x509.NewCertPool()
	}
	if trimmed := strings.TrimSpace(caPEM); trimmed != "" {
		if !roots.AppendCertsFromPEM([]byte(trimmed)) {
			return nil, fmt.Errorf("controller CA PEM contains no certificates")
		}
	}
	return &http.Client{
		Timeout: 10 * time.Second,
		Transport: &http.Transport{
			TLSClientConfig: &tls.Config{
				RootCAs:    roots,
				MinVersion: tls.VersionTLS12,
			},
		},
	}, nil
}

func blockDeviceSizeBytes(devPath string) (uint64, error) {
	sysSizePath := filepath.Join("/sys/class/block", filepath.Base(devPath), "size")
	if raw, err := os.ReadFile(sysSizePath); err == nil {
		if sectors, parseErr := strconv.ParseUint(strings.TrimSpace(string(raw)), 10, 64); parseErr == nil && sectors > 0 {
			return sectors * 512, nil
		}
	}
	f, err := os.Open(devPath)
	if err != nil {
		return 0, fmt.Errorf("open %s: %w", devPath, err)
	}
	defer f.Close()
	var sizeBytes uint64
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), blkGetSize64, uintptr(unsafe.Pointer(&sizeBytes))); errno != 0 {
		return 0, fmt.Errorf("BLKGETSIZE64(%s): %w", devPath, errno)
	}
	return sizeBytes, nil
}

func growRootfs(mountPoint, devPath string) error {
	devBytes, err := blockDeviceSizeBytes(devPath)
	if err != nil {
		return err
	}
	var st syscall.Statfs_t
	if err := syscall.Statfs(mountPoint, &st); err != nil {
		return fmt.Errorf("statfs(%s): %w", mountPoint, err)
	}
	if st.Bsize <= 0 {
		return fmt.Errorf("invalid block size %d for %s", st.Bsize, mountPoint)
	}
	blockSize := uint64(st.Bsize)
	newBlocks := devBytes / blockSize
	if newBlocks <= st.Blocks {
		log.Printf("%s already sized at %d blocks (%d MiB)", mountPoint, st.Blocks, (st.Blocks*blockSize)>>20)
		return nil
	}
	f, err := os.Open(mountPoint)
	if err != nil {
		return fmt.Errorf("open %s: %w", mountPoint, err)
	}
	defer f.Close()
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), ext4IOCResizeFS, uintptr(unsafe.Pointer(&newBlocks))); errno != 0 {
		return fmt.Errorf("EXT4_IOC_RESIZE_FS(%s -> %d blocks): %w", mountPoint, newBlocks, errno)
	}
	log.Printf("grew %s from %d to %d blocks (%d MiB)", mountPoint, st.Blocks, newBlocks, (newBlocks*blockSize)>>20)
	return nil
}

func postKubeconfig(client *http.Client, callback, token string, kubeconfig []byte) error {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, callback, bytes.NewReader(kubeconfig))
	if err != nil {
		return err
	}
	req.Header.Set("X-Cluster-Token", token)
	req.Header.Set("Content-Type", "application/yaml")
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		return fmt.Errorf("controller returned %s: %s", resp.Status, strings.TrimSpace(string(body)))
	}
	return nil
}
