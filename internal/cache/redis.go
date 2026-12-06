package cache

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"net"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// Client — минимальный Redis-клиент на чистом Go (RESP-протокол),
// без внешних зависимостей. Держит соединение, переподключается при сбоях
// и безопасно деградирует, если Redis недоступен (Available() == false).
type Client struct {
	addr string
	mu   sync.Mutex
	conn net.Conn
	rw   *bufio.ReadWriter
	up   atomic.Bool
}

func New(addr string) *Client {
	c := &Client{addr: addr}
	go c.probe()
	return c
}

func (c *Client) Available() bool { return c.up.Load() }

func (c *Client) connect() error {
	if c.conn != nil {
		return nil
	}
	conn, err := net.DialTimeout("tcp", c.addr, 2*time.Second)
	if err != nil {
		return err
	}
	c.conn = conn
	c.rw = bufio.NewReadWriter(bufio.NewReader(conn), bufio.NewWriter(conn))
	return nil
}

func (c *Client) reset() {
	if c.conn != nil {
		_ = c.conn.Close()
		c.conn = nil
		c.rw = nil
	}
}

func (c *Client) probe() {
	for {
		c.mu.Lock()
		err := c.connect()
		if err == nil {
			_, err = c.do("PING")
		}
		c.mu.Unlock()
		c.up.Store(err == nil)
		time.Sleep(2 * time.Second)
	}
}

// do выполняет RESP-команду, кодируя аргументы в массив bulk-строк.
func (c *Client) do(args ...string) (string, error) {
	if c.rw == nil {
		return "", errors.New("redis: нет соединения")
	}
	var b strings.Builder
	fmt.Fprintf(&b, "*%d\r\n", len(args))
	for _, a := range args {
		fmt.Fprintf(&b, "$%d\r\n%s\r\n", len(a), a)
	}
	if _, err := c.rw.WriteString(b.String()); err != nil {
		c.reset()
		return "", err
	}
	if err := c.rw.Flush(); err != nil {
		c.reset()
		return "", err
	}
	return readReply(c.rw.Reader)
}

func readReply(r *bufio.Reader) (string, error) {
	line, err := r.ReadString('\n')
	if err != nil {
		return "", err
	}
	line = strings.TrimRight(line, "\r\n")
	if line == "" {
		return "", errors.New("redis: пустой ответ")
	}
	switch line[0] {
	case '+':
		return line[1:], nil
	case '-':
		return "", errors.New(line[1:])
	case ':':
		return line[1:], nil
	case '$':
		n, _ := strconv.Atoi(line[1:])
		if n < 0 {
			return "", nil
		}
		buf := make([]byte, n+2)
		if _, err := io.ReadFull(r, buf); err != nil {
			return "", err
		}
		return string(buf[:n]), nil
	}
	return "", fmt.Errorf("redis: неизвестный ответ %q", line)
}

func (c *Client) retry(do func() (string, error)) (string, error) {
	var res string
	var err error
	for attempt := 0; attempt < 2; attempt++ {
		if err = c.connect(); err != nil {
			c.reset()
			continue
		}
		if res, err = do(); err == nil {
			return res, nil
		}
		c.reset()
	}
	return res, err
}

// Set сохраняет значение с TTL в секундах.
func (c *Client) Set(key, val string, ttl time.Duration) error {
	_, err := c.retry(func() (string, error) {
		return c.do("SET", key, val, "EX", strconv.Itoa(int(ttl.Seconds())))
	})
	return err
}

// Get возвращает значение по ключу.
func (c *Client) Get(key string) (string, error) {
	return c.retry(func() (string, error) {
		return c.do("GET", key)
	})
}
