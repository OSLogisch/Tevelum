#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#ifndef TD_REVISION
#error "Define the simulated revision at build time"
#endif

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t available = PTHREAD_COND_INITIALIZER;
static char next_message[512];
static char received_message[512];
static int logs_disabled;
static int verbosity_configured;
static int revision_requested;

// This fixture exercises the modern C ABI with a single response slot.
// The test waits for each response before sending another request.
int td_create_client_id(void) {
    if (!logs_disabled || !verbosity_configured || !revision_requested) {
        return -1;
    }
    return 71;
}

void td_send(int client_id, const char *request) {
    if (client_id != 71) {
        return;
    }
    pthread_mutex_lock(&lock);
    if (strstr(request, "\"getAuthorizationState\"")) {
        strcpy(next_message, "{\"@client_id\":71,\"@type\":\"updateAuthorizationState\","
            "\"authorization_state\":{\"@type\":\"authorizationStateWaitTdlibParameters\"}}");
    } else if (strstr(request, "\"getMe\"")) {
        const char *extra_key = "\"@extra\":";
        const char *extra = strstr(request, extra_key);
        long id = extra ? strtol(extra + strlen(extra_key), NULL, 10) : 0;
        snprintf(next_message, sizeof(next_message),
            "{\"@client_id\":71,\"@type\":\"user\",\"@extra\":%ld}", id);
    } else if (strstr(request, "\"close\"")) {
        strcpy(next_message, "{\"@client_id\":71,\"@type\":\"updateAuthorizationState\","
            "\"authorization_state\":{\"@type\":\"authorizationStateClosed\"}}");
    }
    pthread_cond_signal(&available);
    pthread_mutex_unlock(&lock);
}

const char *td_receive(double timeout_seconds) {
    pthread_mutex_lock(&lock);
    if (!next_message[0]) {
        struct timespec deadline;
        clock_gettime(CLOCK_REALTIME, &deadline);
        deadline.tv_sec += (time_t)timeout_seconds;
        pthread_cond_timedwait(&available, &lock, &deadline);
    }
    const int ready = next_message[0] != '\0';
    if (ready) {
        strcpy(received_message, next_message);
        next_message[0] = '\0';
    }
    pthread_mutex_unlock(&lock);
    return ready ? received_message : NULL;
}

const char *td_execute(const char *request) {
    if (strstr(request, "\"setLogStream\"") && strstr(request, "\"logStreamEmpty\"")) {
        logs_disabled = 1;
    } else if (strstr(request, "\"setLogVerbosityLevel\"") && strstr(request, "\"new_verbosity_level\":0")) {
        verbosity_configured = 1;
    } else if (strstr(request, "\"commit_hash\"")) {
        revision_requested = 1;
        return "{\"@type\":\"optionValueString\",\"value\":\"" TD_REVISION "\"}";
    } else {
        return "{\"@type\":\"error\",\"code\":400}";
    }
    return "{\"@type\":\"ok\"}";
}
