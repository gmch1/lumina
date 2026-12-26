#pragma once
#include <stdint.h>
#include <curl/curl.h>

typedef size_t (*lumina_curl_write_cb)(char *ptr, size_t size, size_t nmemb, void *userdata);
typedef int (*lumina_curl_xferinfo_cb)(void *clientp, curl_off_t dltotal, curl_off_t dlnow, curl_off_t ultotal, curl_off_t ulnow);

static inline CURLcode lumina_curl_setopt_str(CURL *curl, CURLoption opt, const char *val) {
    return curl_easy_setopt(curl, opt, val);
}

static inline CURLcode lumina_curl_setopt_long(CURL *curl, CURLoption opt, long val) {
    return curl_easy_setopt(curl, opt, val);
}

static inline CURLcode lumina_curl_setopt_int64(CURL *curl, CURLoption opt, int64_t val) {
    return curl_easy_setopt(curl, opt, (curl_off_t)val);
}

static inline CURLcode lumina_curl_setopt_ptr(CURL *curl, CURLoption opt, void *val) {
    return curl_easy_setopt(curl, opt, val);
}

static inline CURLcode lumina_curl_setopt_slist(CURL *curl, CURLoption opt, struct curl_slist *list) {
    return curl_easy_setopt(curl, opt, list);
}

static inline CURLcode lumina_curl_setopt_writefn(CURL *curl, lumina_curl_write_cb cb) {
    return curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, cb);
}

static inline CURLcode lumina_curl_setopt_headerfn(CURL *curl, lumina_curl_write_cb cb) {
    return curl_easy_setopt(curl, CURLOPT_HEADERFUNCTION, cb);
}

static inline CURLcode lumina_curl_setopt_xferinfofn(CURL *curl, lumina_curl_xferinfo_cb cb) {
    return curl_easy_setopt(curl, CURLOPT_XFERINFOFUNCTION, cb);
}

static inline CURLcode lumina_curl_getinfo_int64(CURL *curl, CURLINFO info, int64_t *outVal) {
    curl_off_t v = -1;
    CURLcode rc = curl_easy_getinfo(curl, info, &v);
    if (outVal) *outVal = (int64_t)v;
    return rc;
}

static inline CURLcode lumina_curl_getinfo_long(CURL *curl, CURLINFO info, long *outVal) {
    long v = 0;
    CURLcode rc = curl_easy_getinfo(curl, info, &v);
    if (outVal) *outVal = v;
    return rc;
}
