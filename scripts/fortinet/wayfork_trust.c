// Evaluate the presented TLS chain against the Mac's trust settings.
// Peer certificates are never installed or treated as trusted anchors.
#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>
#include <openssl/ssl.h>

int wf_trusted(SSL *ssl, const char *hostname)
{
    STACK_OF(X509) *chain = SSL_get_peer_cert_chain(ssl);
    CFStringRef host = CFStringCreateWithCString(NULL, hostname, kCFStringEncodingUTF8);
    CFMutableArrayRef certs = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
    SecPolicyRef policy = NULL;
    SecTrustRef trust = NULL;
    int ok = 0;
    if (!host || !certs || !chain || sk_X509_num(chain) < 1)
        goto done;
    for (int i = 0; i < sk_X509_num(chain); ++i) {
        unsigned char *der = NULL;
        int n = i2d_X509(sk_X509_value(chain, i), &der);
        CFDataRef data = n > 0 ? CFDataCreate(NULL, der, n) : NULL;
        OPENSSL_free(der);
        if (!data) goto done;
        SecCertificateRef cert = SecCertificateCreateWithData(NULL, data);
        CFRelease(data);
        if (!cert) goto done;
        CFArrayAppendValue(certs, cert);
        CFRelease(cert);
    }
    policy = SecPolicyCreateSSL(true, host);
    if (!policy || SecTrustCreateWithCertificates(certs, policy, &trust) != errSecSuccess || !trust)
        goto done;
    ok = SecTrustEvaluateWithError(trust, NULL);
done:
    if (trust) CFRelease(trust);
    if (policy) CFRelease(policy);
    if (certs) CFRelease(certs);
    if (host) CFRelease(host);
    return ok;
}
