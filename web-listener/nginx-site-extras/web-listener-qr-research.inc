location /r/ {
	limit_req zone=background burst=5000;

	proxy_pass http://web_listener_backend_consistent/qr/r/;
	include /etc/nginx/sites-available/proxy-common.inc;
	proxy_set_header Connection "";
	proxy_request_buffering on;
	proxy_buffering off;
	client_max_body_size 1k;
	client_body_timeout 20s;
	proxy_send_timeout 10s;
	proxy_read_timeout 60s;
}
