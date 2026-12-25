#include "AdbBoringSSLBridge.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <openssl/bio.h>
#include <openssl/crypto.h>
#include <openssl/curve25519.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>

/* Exact AOSP constants (packages/modules/adb/tls/tls_connection.cpp & pairing_auth/pairing_auth.cpp):
   NOTE: AOSP passes sizeof(...) WHICH INCLUDES THE TRAILING NUL BYTE for all three labels! */
static const char kAdbExportLabel[] = "adb-label";           /* sizeof == 10 */
static const uint8_t kClientName[] = "adb pair client";      /* sizeof == 16 */
static const uint8_t kServerName[] = "adb pair server";      /* sizeof == 16 */

struct AdbTlsContext {
    SSL_CTX *ssl_ctx;
    SSL *ssl;
    BIO *rbio;
    BIO *wbio;
    AdbTlsVerifyMode verify_mode;
    uint8_t expected_peer_sha256[32];
    int has_expected_peer_sha256;
    uint8_t peer_cert_sha256[32];
    int has_peer_cert_sha256;
    char last_error[256];
};

struct AdbSpake2Context {
    SPAKE2_CTX *spake;
};

static void record_error(AdbTlsContext *ctx, const char *msg) {
    if (!ctx || !msg) return;
    snprintf(ctx->last_error, sizeof(ctx->last_error), "%s", msg);
}

static void record_openssl_error(AdbTlsContext *ctx, const char *prefix, int ssl_err) {
    if (!ctx) return;
    unsigned long err = ERR_get_error();
    if (err != 0) {
        char err_buf[160];
        ERR_error_string_n(err, err_buf, sizeof(err_buf));
        snprintf(ctx->last_error, sizeof(ctx->last_error), "%s: %s", prefix, err_buf);
    } else if (ssl_err == SSL_ERROR_ZERO_RETURN) {
        snprintf(ctx->last_error, sizeof(ctx->last_error), "%s: peer closed TLS stream (close_notify)", prefix);
    } else {
        snprintf(ctx->last_error, sizeof(ctx->last_error), "%s (ssl_err=%d)", prefix, ssl_err);
    }
}

/* Enforced peer X.509 certificate verification callback (never disables peer cert requirement). */
static int adb_cert_verify_cb(X509_STORE_CTX *store_ctx, void *arg) {
    AdbTlsContext *ctx = (AdbTlsContext *)arg;
    if (!store_ctx || !ctx) {
        return 0;
    }

    X509 *cert = X509_STORE_CTX_get0_cert(store_ctx);
    if (!cert) {
        record_error(ctx, "Peer did not present an X.509 certificate");
        return 0;
    }

    EVP_PKEY *pubkey = X509_get0_pubkey(cert);
    if (!pubkey) {
        record_error(ctx, "Peer X.509 certificate has no valid public key");
        return 0;
    }

    unsigned int digest_len = 0;
    if (!X509_digest(cert, EVP_sha256(), ctx->peer_cert_sha256, &digest_len) || digest_len != 32) {
        record_error(ctx, "Failed to compute SHA-256 fingerprint of peer certificate");
        return 0;
    }
    ctx->has_peer_cert_sha256 = 1;

    switch (ctx->verify_mode) {
        case ADB_TLS_VERIFY_PAIRING:
            /* Pairing requires valid self-signed peer X.509 cert + pubkey; authenticity is
               cryptographically bound via TLS 1.3 exporter ("adb-label\0") + SPAKE2 PAKE. */
            return 1;

        case ADB_TLS_VERIFY_ADB_CONNECT:
            /* Matches AOSP packages/modules/adb/transport.cpp (FdConnection::DoTlsHandshake):
               adbd generates an ephemeral self-signed X.509 certificate independently of the
               pairing server. Peer cert presence + valid public key are enforced here; mutual
               TLS authentication is enforced by adbd verifying our Keychain client X.509 cert
               against /data/misc/adb/adb_keys (adbd_tls_verify_cert). */
            return 1;

        case ADB_TLS_VERIFY_PINNED_STRICT:
            if (!ctx->has_expected_peer_sha256) {
                record_error(ctx, "Strict pinned verification requested without expected SHA-256 fingerprint");
                return 0;
            }
            if (CRYPTO_memcmp(ctx->peer_cert_sha256, ctx->expected_peer_sha256, 32) != 0) {
                record_error(ctx, "Peer X.509 certificate fingerprint mismatch (possible MITM or reset device)");
                return 0;
            }
            return 1;

        default:
            record_error(ctx, "Unknown TLS verification mode");
            return 0;
    }
}

int adb_boringssl_self_test(void) {
    static const uint8_t kTestPwd[] = "123456-self-test-secret";
    uint8_t alice_msg[SPAKE2_MAX_MSG_SIZE];
    uint8_t bob_msg[SPAKE2_MAX_MSG_SIZE];
    size_t alice_msg_len = 0;
    size_t bob_msg_len = 0;
    uint8_t alice_key[SPAKE2_MAX_KEY_SIZE];
    uint8_t bob_key[SPAKE2_MAX_KEY_SIZE];
    size_t alice_key_len = 0;
    size_t bob_key_len = 0;

    SPAKE2_CTX *alice = SPAKE2_CTX_new(
        spake2_role_alice,
        kClientName, sizeof(kClientName),
        kServerName, sizeof(kServerName)
    );
    SPAKE2_CTX *bob = SPAKE2_CTX_new(
        spake2_role_bob,
        kServerName, sizeof(kServerName),
        kClientName, sizeof(kClientName)
    );
    if (!alice || !bob) {
        if (alice) SPAKE2_CTX_free(alice);
        if (bob) SPAKE2_CTX_free(bob);
        return 0;
    }

    int ok = 1;
    if (!SPAKE2_generate_msg(alice, alice_msg, &alice_msg_len, sizeof(alice_msg), kTestPwd, sizeof(kTestPwd) - 1) ||
        !SPAKE2_generate_msg(bob, bob_msg, &bob_msg_len, sizeof(bob_msg), kTestPwd, sizeof(kTestPwd) - 1) ||
        !SPAKE2_process_msg(alice, alice_key, &alice_key_len, sizeof(alice_key), bob_msg, bob_msg_len) ||
        !SPAKE2_process_msg(bob, bob_key, &bob_key_len, sizeof(bob_key), alice_msg, alice_msg_len) ||
        alice_key_len == 0 ||
        alice_key_len != bob_key_len ||
        CRYPTO_memcmp(alice_key, bob_key, alice_key_len) != 0) {
        ok = 0;
    }

    SPAKE2_CTX_free(alice);
    SPAKE2_CTX_free(bob);
    return ok;
}

AdbTlsContext *adb_tls_create(
    const uint8_t *cert_der, size_t cert_len,
    const uint8_t *rsa_key_der, size_t rsa_key_len,
    AdbTlsVerifyMode verify_mode,
    const uint8_t *expected_peer_sha256, size_t expected_peer_sha256_len
) {
    if (!cert_der || cert_len == 0 || !rsa_key_der || rsa_key_len == 0) {
        return NULL;
    }
    if (verify_mode == ADB_TLS_VERIFY_PINNED_STRICT && (!expected_peer_sha256 || expected_peer_sha256_len != 32)) {
        return NULL;
    }

    AdbTlsContext *ctx = (AdbTlsContext *)calloc(1, sizeof(AdbTlsContext));
    if (!ctx) return NULL;
    ctx->verify_mode = verify_mode;
    if (expected_peer_sha256 && expected_peer_sha256_len == 32) {
        memcpy(ctx->expected_peer_sha256, expected_peer_sha256, 32);
        ctx->has_expected_peer_sha256 = 1;
    }

    ERR_clear_error();

    ctx->ssl_ctx = SSL_CTX_new(TLS_client_method());
    if (!ctx->ssl_ctx) {
        record_openssl_error(ctx, "SSL_CTX_new failed", SSL_ERROR_SSL);
        goto fail;
    }

    if (!SSL_CTX_set_min_proto_version(ctx->ssl_ctx, TLS1_3_VERSION) ||
        !SSL_CTX_set_max_proto_version(ctx->ssl_ctx, TLS1_3_VERSION)) {
        record_openssl_error(ctx, "TLS 1.3 protocol version configuration failed", SSL_ERROR_SSL);
        goto fail;
    }

    /* Enforce mutual TLS peer certificate presentation & custom verification callback */
    SSL_CTX_set_verify(ctx->ssl_ctx, SSL_VERIFY_PEER | SSL_VERIFY_FAIL_IF_NO_PEER_CERT, NULL);
    SSL_CTX_set_cert_verify_callback(ctx->ssl_ctx, adb_cert_verify_cb, ctx);

    if (SSL_CTX_use_certificate_ASN1(ctx->ssl_ctx, (int)cert_len, cert_der) != 1) {
        record_openssl_error(ctx, "SSL_CTX_use_certificate_ASN1 failed", SSL_ERROR_SSL);
        goto fail;
    }
    if (SSL_CTX_use_PrivateKey_ASN1(EVP_PKEY_RSA, ctx->ssl_ctx, rsa_key_der, (long)rsa_key_len) != 1) {
        record_openssl_error(ctx, "SSL_CTX_use_PrivateKey_ASN1 failed", SSL_ERROR_SSL);
        goto fail;
    }
    if (SSL_CTX_check_private_key(ctx->ssl_ctx) != 1) {
        record_openssl_error(ctx, "Client X.509 certificate does not match RSA private key", SSL_ERROR_SSL);
        goto fail;
    }

    ctx->ssl = SSL_new(ctx->ssl_ctx);
    if (!ctx->ssl) {
        record_openssl_error(ctx, "SSL_new failed", SSL_ERROR_SSL);
        goto fail;
    }

    ctx->rbio = BIO_new(BIO_s_mem());
    ctx->wbio = BIO_new(BIO_s_mem());
    if (!ctx->rbio || !ctx->wbio) {
        if (ctx->rbio) BIO_free(ctx->rbio);
        if (ctx->wbio) BIO_free(ctx->wbio);
        goto fail;
    }

    BIO_set_mem_eof_return(ctx->rbio, -1);
    BIO_set_mem_eof_return(ctx->wbio, -1);
    SSL_set_bio(ctx->ssl, ctx->rbio, ctx->wbio);
    SSL_set_connect_state(ctx->ssl);
    return ctx;

fail:
    adb_tls_destroy(ctx);
    return NULL;
}

void adb_tls_destroy(AdbTlsContext *ctx) {
    if (!ctx) return;
    if (ctx->ssl) SSL_free(ctx->ssl); /* also frees attached rbio/wbio */
    if (ctx->ssl_ctx) SSL_CTX_free(ctx->ssl_ctx);
    OPENSSL_cleanse(ctx, sizeof(*ctx));
    free(ctx);
}

int adb_tls_feed_network_input(AdbTlsContext *ctx, const uint8_t *data, size_t len) {
    if (!ctx || !ctx->rbio || !data || len == 0) return -1;
    return BIO_write(ctx->rbio, data, (int)len);
}

int adb_tls_has_pending_output(AdbTlsContext *ctx) {
    if (!ctx || !ctx->wbio) return 0;
    return BIO_ctrl_pending(ctx->wbio) > 0 ? 1 : 0;
}

int adb_tls_drain_network_output(AdbTlsContext *ctx, uint8_t *out_buf, size_t max_len) {
    if (!ctx || !ctx->wbio || !out_buf || max_len == 0) return -1;
    int pending = (int)BIO_ctrl_pending(ctx->wbio);
    if (pending <= 0) return 0;
    int to_read = pending < (int)max_len ? pending : (int)max_len;
    int n = BIO_read(ctx->wbio, out_buf, to_read);
    return n > 0 ? n : 0;
}

int adb_tls_do_handshake(AdbTlsContext *ctx) {
    if (!ctx || !ctx->ssl) return -1;
    ctx->last_error[0] = '\0';
    ERR_clear_error();
    int ret = SSL_do_handshake(ctx->ssl);
    if (ret == 1) return 1;
    int err = SSL_get_error(ctx->ssl, ret);
    if (err == SSL_ERROR_WANT_READ || err == SSL_ERROR_WANT_WRITE) return 0;
    if (ctx->last_error[0] == '\0') {
        record_openssl_error(ctx, "TLS 1.3 handshake failed", err);
    }
    return -err;
}

int adb_tls_get_peer_cert_sha256(AdbTlsContext *ctx, uint8_t out_sha256[32]) {
    if (!ctx || !out_sha256 || !ctx->has_peer_cert_sha256) return 0;
    memcpy(out_sha256, ctx->peer_cert_sha256, 32);
    return 1;
}

void adb_tls_get_last_error(AdbTlsContext *ctx, char *out_buf, size_t max_len) {
    if (!out_buf || max_len == 0) return;
    if (!ctx || ctx->last_error[0] == '\0') {
        out_buf[0] = '\0';
        return;
    }
    snprintf(out_buf, max_len, "%s", ctx->last_error);
}

int adb_tls_export_keying_material(AdbTlsContext *ctx, uint8_t *out_buf, size_t out_len) {
    if (!ctx || !ctx->ssl || !out_buf || out_len == 0) return 0;
    ERR_clear_error();
    /* CRITICAL AOSP MATCH: sizeof(kAdbExportLabel) == 10 (includes trailing NUL terminator)! */
    return SSL_export_keying_material(
        ctx->ssl,
        out_buf,
        out_len,
        kAdbExportLabel,
        sizeof(kAdbExportLabel),
        NULL,
        0,
        0
    );
}

int adb_tls_read_plaintext(AdbTlsContext *ctx, uint8_t *out_buf, size_t max_len) {
    if (!ctx || !ctx->ssl || !out_buf || max_len == 0) return -1;
    ctx->last_error[0] = '\0';
    ERR_clear_error();
    int n = SSL_read(ctx->ssl, out_buf, (int)max_len);
    if (n > 0) return n;
    int err = SSL_get_error(ctx->ssl, n);
    if (err == SSL_ERROR_WANT_READ || err == SSL_ERROR_WANT_WRITE) return 0;
    if (ctx->last_error[0] == '\0') {
        record_openssl_error(ctx, "TLS read failed", err);
    }
    return -1;
}

int adb_tls_write_plaintext(AdbTlsContext *ctx, const uint8_t *data, size_t len) {
    if (!ctx || !ctx->ssl || !data || len == 0) return -1;
    ctx->last_error[0] = '\0';
    ERR_clear_error();
    int n = SSL_write(ctx->ssl, data, (int)len);
    if (n > 0) return n;
    int err = SSL_get_error(ctx->ssl, n);
    if (err == SSL_ERROR_WANT_READ || err == SSL_ERROR_WANT_WRITE) return 0;
    if (ctx->last_error[0] == '\0') {
        record_openssl_error(ctx, "TLS write failed", err);
    }
    return -1;
}

AdbSpake2Context *adb_spake2_create_client(
    const uint8_t *password, size_t password_len,
    uint8_t *out_msg, size_t *out_msg_len
) {
    if (!password || password_len == 0 || !out_msg || !out_msg_len) return NULL;
    AdbSpake2Context *ctx = (AdbSpake2Context *)calloc(1, sizeof(AdbSpake2Context));
    if (!ctx) return NULL;

    /* CRITICAL AOSP MATCH: sizeof(kClientName) == 16 and sizeof(kServerName) == 16 (including NUL)! */
    ctx->spake = SPAKE2_CTX_new(
        spake2_role_alice,
        kClientName, sizeof(kClientName),
        kServerName, sizeof(kServerName)
    );
    if (!ctx->spake) {
        free(ctx);
        return NULL;
    }

    size_t generated = 0;
    if (!SPAKE2_generate_msg(ctx->spake, out_msg, &generated, *out_msg_len, password, password_len)) {
        SPAKE2_CTX_free(ctx->spake);
        free(ctx);
        return NULL;
    }
    *out_msg_len = generated;
    return ctx;
}

int adb_spake2_process_server_msg(
    AdbSpake2Context *ctx,
    const uint8_t *server_msg, size_t server_msg_len,
    uint8_t *out_key, size_t *out_key_len, size_t max_key_len
) {
    if (!ctx || !ctx->spake || !server_msg || !out_key || !out_key_len) return 0;
    return SPAKE2_process_msg(ctx->spake, out_key, out_key_len, max_key_len, server_msg, server_msg_len);
}

void adb_spake2_destroy(AdbSpake2Context *ctx) {
    if (!ctx) return;
    if (ctx->spake) SPAKE2_CTX_free(ctx->spake);
    free(ctx);
}
