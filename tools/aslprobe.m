// Dump recent ASL log lines from Bluetooth subsystems.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <asl.h>

int main(int argc, char **argv) {
    setbuf(stdout, NULL);
    const char *sender = argc > 1 ? argv[1] : NULL;
    aslmsg q = asl_new(ASL_TYPE_QUERY);
    if (sender) asl_set_query(q, ASL_KEY_SENDER, sender, ASL_QUERY_OP_EQUAL);
    if (argc > 2) asl_set_query(q, ASL_KEY_MSG, argv[2], ASL_QUERY_OP_SUBSTRING);
    aslresponse r = asl_search(NULL, q);
    if (!r) { printf("no asl response\n"); return 1; }
    aslmsg m;
    int n = 0;
    while ((m = asl_next(r)) != NULL) {
        const char *time = asl_get(m, ASL_KEY_TIME);
        const char *s = asl_get(m, ASL_KEY_SENDER);
        const char *msg = asl_get(m, ASL_KEY_MSG);
        printf("%s %s: %s\n", time ? time : "?", s ? s : "?", msg ? msg : "");
        n++;
    }
    asl_release(r);
    fprintf(stderr, "total %d\n", n);
    return 0;
}
