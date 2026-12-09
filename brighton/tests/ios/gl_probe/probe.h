#ifndef PROBE_H
#define PROBE_H
extern int probe_failures;
#define PROBE_CHECK(condition) do { if (!(condition)) { printf("FAIL %s:%d %s\n", __FILE__, __LINE__, #condition); probe_failures++; } } while (0)
void probe_es1(void);
void probe_drawable(void);
#endif
