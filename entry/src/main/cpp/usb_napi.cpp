#include "usb_session.h"
#include "xz/xz.h"

#include <algorithm>
#include <cstdint>
#include <cstring>
#include <napi/native_api.h>
#include <stdexcept>
#include <string>
#include <vector>

namespace {
using Session = std::shared_ptr<UsbSession>;

void Check(napi_status status)
{
    if (status != napi_ok) {
        throw std::runtime_error("原生 USB 模块参数或运行环境无效");
    }
}

int32_t Number(napi_env env, napi_value value)
{
    int32_t result = 0;
    Check(napi_get_value_int32(env, value, &result));
    return result;
}

Session GetSession(napi_env env, napi_value object)
{
    void *pointer = nullptr;
    Check(napi_unwrap(env, object, &pointer));
    if (pointer == nullptr) {
        throw std::runtime_error("原生 USB 会话无效");
    }
    return *static_cast<Session *>(pointer);
}

void ReadArguments(napi_env env, napi_callback_info info, napi_value *values, size_t count)
{
    size_t actual = count;
    Check(napi_get_cb_info(env, info, &actual, values, nullptr, nullptr));
    if (actual != count) {
        throw std::runtime_error("原生 USB 参数数量无效");
    }
}

napi_value Throw(napi_env env, const std::exception &error)
{
    napi_throw_error(env, nullptr, error.what());
    return nullptr;
}

napi_value Open(napi_env env, napi_callback_info info)
{
    try {
        napi_value args[5]{};
        ReadArguments(env, info, args, 5);
        const auto fd = Number(env, args[0]);
        const auto control = Number(env, args[1]);
        const auto data = Number(env, args[2]);
        const auto input = Number(env, args[3]);
        const auto output = Number(env, args[4]);
        auto session = std::make_unique<Session>(UsbSession::Open(fd, control, data, input, output));
        napi_value object = nullptr;
        Check(napi_create_object(env, &object));
        Check(napi_wrap(env, object, session.get(),
            [](napi_env, void *data, void *) { delete static_cast<Session *>(data); }, nullptr, nullptr));
        session.release();
        return object;
    } catch (const std::exception &error) {
        return Throw(env, error);
    }
}

struct Operation {
    Session session;
    std::vector<uint8_t> data;
    unsigned timeout = 0;
    size_t count = 0;
    bool writing = false;
    std::string error;
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
};

void Execute(napi_env, void *context)
{
    auto &operation = *static_cast<Operation *>(context);
    try {
        operation.count = operation.writing ?
            operation.session->Write(operation.data.data(), operation.data.size(), operation.timeout) :
            operation.session->Read(operation.data.data(), operation.data.size(), operation.timeout);
    } catch (const std::exception &error) {
        operation.error = error.what();
    }
}

void Complete(napi_env env, napi_status status, void *context)
{
    std::unique_ptr<Operation> operation(static_cast<Operation *>(context));
    napi_value result = nullptr;
    try {
        Check(status);
        if (!operation->error.empty()) {
            throw std::runtime_error(operation->error);
        }
        if (operation->writing) {
            Check(napi_create_uint32(env, operation->count, &result));
        } else {
            napi_value buffer = nullptr;
            void *output = nullptr;
            Check(napi_create_arraybuffer(env, operation->count, &output, &buffer));
            if (operation->count > 0) {
                std::memcpy(output, operation->data.data(), operation->count);
            }
            Check(napi_create_typedarray(env, napi_uint8_array, operation->count, buffer, 0, &result));
        }
        napi_resolve_deferred(env, operation->deferred, result);
    } catch (const std::exception &error) {
        napi_value message = nullptr;
        napi_create_string_utf8(env, error.what(), NAPI_AUTO_LENGTH, &message);
        napi_create_error(env, nullptr, message, &result);
        napi_reject_deferred(env, operation->deferred, result);
    }
    napi_delete_async_work(env, operation->work);
}

napi_value Queue(napi_env env, napi_callback_info info, bool writing)
{
    try {
        napi_value args[3]{};
        ReadArguments(env, info, args, 3);
        auto operation = std::make_unique<Operation>();
        operation->session = GetSession(env, args[0]);
        operation->writing = writing;
        const auto timeout = Number(env, args[2]);
        if (timeout <= 0 || timeout > 2000) {
            throw std::runtime_error("原生 USB 超时参数无效");
        }
        operation->timeout = timeout;
        if (writing) {
            napi_typedarray_type type{};
            size_t length = 0;
            void *data = nullptr;
            Check(napi_get_typedarray_info(env, args[1], &type, &length, &data, nullptr, nullptr));
            if (type != napi_uint8_array || length == 0 || length > 65536 || data == nullptr) {
                throw std::runtime_error("原生 USB 写入缓冲区无效");
            }
            auto *bytes = static_cast<uint8_t *>(data);
            operation->data.assign(bytes, bytes + length);
        } else {
            const auto length = Number(env, args[1]);
            if (length <= 0 || length > 65536) {
                throw std::runtime_error("原生 USB 读取长度无效");
            }
            operation->data.resize(length);
        }
        napi_value result = nullptr;
        napi_value name = nullptr;
        Check(napi_create_promise(env, &operation->deferred, &result));
        Check(napi_create_string_utf8(env, "Px4Usb", NAPI_AUTO_LENGTH, &name));
        Check(napi_create_async_work(env, nullptr, name, Execute, Complete, operation.get(), &operation->work));
        const auto status = napi_queue_async_work(env, operation->work);
        if (status != napi_ok) {
            napi_delete_async_work(env, operation->work);
            Check(status);
        }
        operation.release();
        return result;
    } catch (const std::exception &error) {
        return Throw(env, error);
    }
}

napi_value Read(napi_env env, napi_callback_info info)
{
    return Queue(env, info, false);
}

napi_value Write(napi_env env, napi_callback_info info)
{
    return Queue(env, info, true);
}

napi_value Close(napi_env env, napi_callback_info info)
{
    try {
        napi_value args[1]{};
        napi_value result = nullptr;
        ReadArguments(env, info, args, 1);
        GetSession(env, args[0])->Close();
        Check(napi_get_undefined(env, &result));
        return result;
    } catch (const std::exception &error) {
        return Throw(env, error);
    }
}

napi_value Diagnostics(napi_env env, napi_callback_info info)
{
    try {
        napi_value args[1]{};
        napi_value result = nullptr;
        ReadArguments(env, info, args, 1);
        const auto message = GetSession(env, args[0])->Diagnostics();
        Check(napi_create_string_utf8(env, message.c_str(), message.size(), &result));
        return result;
    } catch (const std::exception &error) {
        return Throw(env, error);
    }
}

napi_value DecodeMetadataXz(napi_env env, napi_callback_info info)
{
    try {
        napi_value args[1]{};
        ReadArguments(env, info, args, 1);
        napi_typedarray_type type{};
        size_t size = 0;
        void *data = nullptr;
        Check(napi_get_typedarray_info(env, args[0], &type, &size, &data, nullptr, nullptr));
        if (type != napi_uint8_array || data == nullptr || size == 0 || size > 1024 * 1024) {
            throw std::runtime_error("PX4 参数说明的压缩文件尺寸无效");
        }
        static const bool checksInitialized = [] {
            xz_crc32_init();
            xz_crc64_init();
            return true;
        }();
        (void)checksInitialized;
        std::vector<uint8_t> output(4 * 1024 * 1024);
        std::unique_ptr<xz_dec, decltype(&xz_dec_end)> decoder(xz_dec_init(XZ_SINGLE, 0), xz_dec_end);
        if (!decoder) {
            throw std::runtime_error("无法初始化 XZ 解压器");
        }
        xz_buf buffer{static_cast<const uint8_t *>(data), 0, size, output.data(), 0, output.size()};
        const auto status = xz_dec_run(decoder.get(), &buffer);
        if (status != XZ_STREAM_END) {
            throw std::runtime_error("PX4 XZ 解压失败（状态 " + std::to_string(status) + "）");
        }
        const size_t padding = size - buffer.in_pos;
        if (padding % 4 != 0 || !std::all_of(buffer.in + buffer.in_pos, buffer.in + size,
            [](uint8_t value) { return value == 0; })) {
            throw std::runtime_error("PX4 XZ 文件末尾数据无效");
        }
        napi_value result = nullptr;
        Check(napi_create_string_utf8(env, reinterpret_cast<const char *>(output.data()), buffer.out_pos, &result));
        return result;
    } catch (const std::exception &error) {
        return Throw(env, error);
    }
}

napi_value Initialize(napi_env env, napi_value exports)
{
    napi_property_descriptor functions[] = {
        {"open", nullptr, Open, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"read", nullptr, Read, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"write", nullptr, Write, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"close", nullptr, Close, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"diagnostics", nullptr, Diagnostics, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"decodeMetadataXz", nullptr, DecodeMetadataXz, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(functions) / sizeof(functions[0]), functions);
    return exports;
}

napi_module module{1, 0, nullptr, Initialize, "px4_usb", nullptr, {}};
}

extern "C" __attribute__((constructor)) void RegisterPx4Usb()
{
    napi_module_register(&module);
}
