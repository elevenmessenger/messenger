package bot

// jsonClient is the runtime-free HTTP helper the factory uses (it acts for
// bots whose engines aren't up yet). Errors surface the server's {"error"}
// body, so policy answers ("bot quota reached") read as themselves.

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"
)

type jsonClient struct {
	base string
	http *http.Client
}

func newJSONClient(base string) *jsonClient {
	return &jsonClient{base: base, http: &http.Client{Timeout: 30 * time.Second}}
}

func (c *jsonClient) do(method, path string, body any, out any) error {
	var reader io.Reader
	if body != nil {
		data, err := json.Marshal(body)
		if err != nil {
			return err
		}
		reader = strings.NewReader(string(data))
	}
	req, err := http.NewRequest(method, c.base+path, reader)
	if err != nil {
		return err
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		var e struct {
			Error string `json:"error"`
		}
		raw, _ := io.ReadAll(io.LimitReader(resp.Body, 2048))
		if json.Unmarshal(raw, &e) == nil && e.Error != "" {
			return fmt.Errorf("%s", e.Error)
		}
		return fmt.Errorf("%s: server %d", path, resp.StatusCode)
	}
	if out == nil {
		return nil
	}
	return json.NewDecoder(resp.Body).Decode(out)
}

func (c *jsonClient) post(path string, body any, out any) error {
	return c.do(http.MethodPost, path, body, out)
}

func (c *jsonClient) get(path string, out any) error {
	return c.do(http.MethodGet, path, nil, out)
}
