#ifndef BRIGHTON_DNS_H
#define BRIGHTON_DNS_H

#include <stddef.h>
#include <stdint.h>

/* the ios resolver at 10.0.2.3. names are resolved with the host's
   getaddrinfo, which follows the phone's own dns, private dns and vpn
   settings without the app having to know any server address. only what a
   single question needs is parsed: the ios link is ipv4, so A records are
   answered, AAAA gets an empty answer and other types are refused */

#define BRIGHTON_DNS_NAME_MAX 253
#define BRIGHTON_DNS_ANSWERS_MAX 16
#define BRIGHTON_DNS_MESSAGE_MAX 512

#define BRIGHTON_DNS_TYPE_A 1
#define BRIGHTON_DNS_TYPE_AAAA 28
#define BRIGHTON_DNS_CLASS_IN 1

#define BRIGHTON_DNS_NOERROR 0
#define BRIGHTON_DNS_FORMERR 1
#define BRIGHTON_DNS_SERVFAIL 2
#define BRIGHTON_DNS_NXDOMAIN 3
#define BRIGHTON_DNS_NOTIMP 4

typedef struct {
    uint16_t id;
    uint16_t flags;
    uint16_t type;
    uint16_t class_;
    char name[BRIGHTON_DNS_NAME_MAX + 1];
    size_t question_length; /* the encoded question, echoed in the answer */
    uint8_t question[BRIGHTON_DNS_NAME_MAX + 2 + 4];
} brighton_dns_query;

/* 0 for a standard query with one question, -1 when the message is not one.
   a query with a name that cannot be passed to getaddrinfo (a label with a
   dot or nul in it) parses, with name left empty */
int brighton_dns_parse(const uint8_t *message, size_t length, brighton_dns_query *query);

/* the reply to query with rcode and, for NOERROR, up to
   BRIGHTON_DNS_ANSWERS_MAX ipv4 addresses. returns the length, 0 when
   capacity is too small */
size_t brighton_dns_answer(const brighton_dns_query *query, int rcode,
                           const uint8_t (*addresses)[4], size_t count, uint32_t ttl,
                           uint8_t *out, size_t capacity);

#endif
