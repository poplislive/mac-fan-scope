#include "FanRead.h"
#include <IOKit/IOKitLib.h>
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <math.h>

// AppleSMC read protocol, independently implemented from public SMCKit/Stats references.
typedef struct {
    uint32_t key;
    uint8_t reserved0[24];
    uint32_t size, type;
    uint8_t attributes, reserved1[3], result, status, operation, reserved2;
    uint32_t index;
    uint8_t data[32];
} ReadMessage;
_Static_assert(sizeof(ReadMessage) == 80 && offsetof(ReadMessage, data) == 48 &&
               offsetof(ReadMessage, operation) == 42, "Unexpected AppleSMC ABI");
static uint32_t code(const char *s) {
    return ((uint32_t)(uint8_t)s[0]<<24)|((uint32_t)(uint8_t)s[1]<<16)|
           ((uint32_t)(uint8_t)s[2]<<8)|(uint8_t)s[3];
}
static bool exchange(io_connect_t connection, ReadMessage *in, ReadMessage *out) {
    size_t n = sizeof *out;
    memset(out, 0, sizeof *out);
    return IOConnectCallStructMethod(connection, 2, in, sizeof *in, out, &n)
        == KERN_SUCCESS && n == sizeof *out && out->result == 0;
}
bool readTelemetry(const char *key, double *value) {
    const char *allowed[] = {"FNum","F0Ac","F0Md","F0Tg","F0Mn","F0Mx","Te05","Te09","Tp01","Tp05","Tp09","Tp0D","Tp0V","Tp0Y","Tg0G","Tg0H","Tg0K","Tg0L","Tm0p"};
    bool found = false;
    for (size_t i=0; i<sizeof allowed/sizeof *allowed; i++) if (!strcmp(key, allowed[i])) found=true;
    if (!found || !value) return false;
    io_service_t smc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (!smc) return false;
    io_connect_t connection = IO_OBJECT_NULL;
    kern_return_t opened = IOServiceOpen(smc, mach_task_self(), 0, &connection);
    IOObjectRelease(smc);
    if (opened != KERN_SUCCESS) return false;
    ReadMessage in = {.key=code(key), .operation=9}, out;
    bool ok = exchange(connection, &in, &out);
    uint32_t size=out.size, type=out.type;
    if (ok && size > 0 && size <= sizeof out.data) {
        in.operation=5; in.size=size;
        ok=exchange(connection, &in, &out);
    } else ok=false;
    IOServiceClose(connection);
    if (!ok) return false;
    uint16_t u=((uint16_t)out.data[0]<<8)|out.data[1];
    if (type==code("flt ") && size==4) {float f; memcpy(&f,out.data,4); *value=f;}
    else if (type==code("sp78") && size==2) *value=(int16_t)u/256.0;
    else if (type==code("fpe2") && size==2) *value=u/4.0;
    else if (type==code("ui16") && size==2) *value=u;
    else if (type==code("ui8 ") && size==1) *value=out.data[0];
    else return false;
    return isfinite(*value);
}
