#include "wxfc.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

enum { SAMPLE_COUNT = 5, LARGE_COUNT = 8000000, CAPACITY = LARGE_COUNT * 8 + 128 };

typedef struct {
    unsigned char *input;
    void *scratch;
    unsigned char *output;
    WxfSlot slots[8];
} Bench;

static void require(int condition, const char *message)
{
    if (!condition) {
        fprintf(stderr, "benchmark: %s\n", message);
        exit(EXIT_FAILURE);
    }
}

static double load_f64(const unsigned char *data)
{
    const uint16_t one = 1;
    double value;
    if (*(const unsigned char *)&one) {
        memcpy(&value, data, sizeof(value));
    } else {
        uint64_t bits = 0;
        for (size_t i = 0; i < sizeof(bits); ++i)
            bits |= (uint64_t)data[i] << (8 * i);
        memcpy(&value, &bits, sizeof(value));
    }
    return value;
}

static unsigned char *put_f64(unsigned char *out, double value)
{
    uint64_t bits;
    memcpy(&bits, &value, sizeof(bits));
    for (size_t i = 0; i < sizeof(bits); ++i)
        *out++ = (unsigned char)(bits >> (8 * i));
    return out;
}

static unsigned char *put_varuint(unsigned char *out, uint32_t value)
{
    while (value >= 128) {
        *out++ = (unsigned char)((value & 127) | 128);
        value >>= 7;
    }
    *out++ = (unsigned char)value;
    return out;
}

static size_t array_request(unsigned char *input, const char *head,
                            uint32_t count, unsigned token, int affine)
{
    size_t name_length = strlen(head);
    unsigned char *out = input;
    *out++ = '8';
    *out++ = ':';
    *out++ = 'f';
    *out++ = affine ? 3 : 1;
    *out++ = 's';
    *out++ = (unsigned char)name_length;
    memcpy(out, head, name_length);
    out += name_length;
    *out++ = (unsigned char)token;
    *out++ = WXF_F64;
    *out++ = 1;
    out = put_varuint(out, count);
    for (uint32_t i = 0; i < count; ++i)
        out = put_f64(out, 2.0 + (i & 3));
    if (affine) {
        *out++ = 'r';
        out = put_f64(out, 1.25);
        *out++ = 'r';
        out = put_f64(out, 0.5);
    }
    return (size_t)(out - input);
}

static WxfValue add_three(WxfArgs *args, uint32_t argc)
{
    (void)argc;
    int64_t a = wxf_next_int(args);
    int64_t b = wxf_next_int(args);
    int64_t c = wxf_next_int(args);
    return wxf_int(a + b + c);
}

static WxfValue sum_squares(WxfArgs *args, uint32_t argc)
{
    (void)argc;
    const WxfArray *array = wxf_next_array(args);
    const unsigned char *data = array->data;
    double sum = 0;
    for (uint32_t i = 0; i < array->count; ++i) {
        double value = load_f64(data + (size_t)i * 8);
        sum += value * value;
    }
    return wxf_real(sum);
}

static WxfValue scale_add(WxfArgs *args, uint32_t argc)
{
    (void)argc;
    const WxfArray *array = wxf_next_array(args);
    double scale = wxf_next_real(args);
    double bias = wxf_next_real(args);
    const unsigned char *data = array->data;
    size_t bytes = (size_t)array->count * sizeof(double);
    double *result = wxf_alloc(args, bytes);
    for (uint32_t i = 0; i < array->count; ++i)
        result[i] = scale * load_f64(data + (size_t)i * 8) + bias;
    return wxf_make_array(args, WXF_F64, result, 1, &array->count);
}

static size_t evaluate(Bench *bench, size_t input_size)
{
    return wxf_eval(bench->input, input_size, bench->scratch, CAPACITY,
                    bench->output, CAPACITY, bench->slots, 8);
}

static struct timespec now(void)
{
    struct timespec time;
    require(timespec_get(&time, TIME_UTC) == TIME_UTC, "could not read clock");
    return time;
}

static size_t measure(Bench *bench, const char *label, size_t input_size,
                      unsigned repeats)
{
    size_t used = evaluate(bench, input_size);
    double median[SAMPLE_COUNT];
    for (unsigned sample = 0; sample < SAMPLE_COUNT; ++sample) {
        struct timespec start = now();
        for (unsigned i = 0; i < repeats; ++i)
            used = evaluate(bench, input_size);
        struct timespec end = now();

        double ns = (double)(end.tv_sec - start.tv_sec) * 1e9 +
                    (double)(end.tv_nsec - start.tv_nsec);
        require(ns > 0, "clock moved backward");
        double time = ns / repeats;
        unsigned position = sample;
        while (position && median[position - 1] > time) {
            median[position] = median[position - 1];
            --position;
        }
        median[position] = time;
    }

    printf("%-32s %11zu %11zu %14.1f\n", label, input_size, used, median[SAMPLE_COUNT / 2]);
    return used;
}

static void bench_arrays(Bench *bench, uint32_t count, unsigned token,
                         unsigned repeats, const char *sum_label, const char *scale_label)
{
    size_t size = array_request(bench->input, "SumSquares", count, token, 0);
    size_t used = measure(bench, sum_label, size, repeats);
    require(used == 11 && memcmp(bench->output, "8:r", 3) == 0 &&
            load_f64(bench->output + 3) == (double)(count / 4) * 54.0,
            "unexpected sum of squares");

    size = array_request(bench->input, "ScaleAdd", count, token, 1);
    used = measure(bench, scale_label, size, repeats);
    size_t payload_size = (size_t)count * 8;
    require(used > payload_size && memcmp(bench->output, "8:\xc1\x23\x01", 5) == 0,
            "unexpected scale-add result header");
    const unsigned char *data = bench->output + used - payload_size;
    for (uint32_t i = 0; i < count; ++i)
        require(load_f64(data + (size_t)i * 8) == 1.25 * (2.0 + (i & 3)) + 0.5,
                "unexpected scale-add result value");
}

int main(void)
{
    Bench bench = {
        .input = malloc(CAPACITY), .scratch = malloc(CAPACITY), .output = malloc(CAPACITY)
    };
    require(bench.input && bench.scratch && bench.output, "could not allocate buffers");
    const WxfBinding bindings[] = {
        {"Global`MySymbol1", add_three}, {"SumSquares", sum_squares}, {"ScaleAdd", scale_add}
    };
    wxf_dispatch_init(bench.slots, 8, bindings, sizeof(bindings) / sizeof(bindings[0]));

    printf("%-32s %11s %11s %14s\n", "Workload", "Input bytes", "Output bytes", "Median ns/eval");
    const char small[] = "8:f\3s\x10Global`MySymbol1C\1C\2C\3";
    memcpy(bench.input, small, sizeof(small) - 1);
    size_t used = measure(&bench, "Add three integers", sizeof(small) - 1, 1000000);
    require(used == 4 && memcmp(bench.output, "8:C\6", 4) == 0, "unexpected integer sum");
    bench_arrays(&bench, 16, 0xc1, 500000, "Packed16 sum of squares", "Packed16 scale-add");
    bench_arrays(&bench, 1000000, 0xc1, 100, "Packed1M sum of squares", "Packed1M scale-add");
    bench_arrays(&bench, LARGE_COUNT, 0xc2, 12, "NumericArray8M sum of squares",
                 "NumericArray8M scale-add");

    free(bench.output);
    free(bench.scratch);
    free(bench.input);
    return EXIT_SUCCESS;
}
