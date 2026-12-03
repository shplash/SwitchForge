#include "KingProbeReport.h"

#include <errno.h>
#include <string.h>

void dm_king_probe_precall(int diagnostic_mode, KingProbeResult *result);
void dm_king_probe_call_checked(KingProbeResult *result);

int dm_king_probe_execute(KingProbeResult *result, const char *report_path) {
    if (!result || !report_path || !report_path[0] || !result->diagnostic_enabled) {
        errno = EINVAL;
        return 0;
    }
    char timestamp[sizeof result->timestamp];
    memcpy(timestamp, result->timestamp, sizeof timestamp);
    dm_king_probe_precall(1, result);
    memcpy(result->timestamp, timestamp, sizeof result->timestamp);
    if (!dm_king_probe_write_report(result, report_path, 0)) return 0;
    if (dm_king_probe_ready(result)) dm_king_probe_call_checked(result);
    return 1;
}
