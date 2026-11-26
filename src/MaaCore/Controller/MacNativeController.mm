#include "MacNativeController.h"

#if defined(__APPLE__) && ASST_WITH_MAC_NATIVE

#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>

#include <MaaFramework/MaaAPI.h>

#include "MaaUtils/NoWarningCV.hpp"
#include "Utils/Logger.hpp"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <mutex>
#include <optional>
#include <thread>

namespace asst::mac_native {
constexpr int Width = 1280;
constexpr int Height = 720;

struct Window {
    CGWindowID id = 0;
    int width = 0;
    int height = 0;
    bool operator==(const Window&) const = default;
};

static Window find_window(const std::string& bundle_id)
{
    @autoreleasepool {
        NSArray* apps = [NSRunningApplication runningApplicationsWithBundleIdentifier:[NSString stringWithUTF8String:bundle_id.c_str()]];
        if (apps.count != 1) {
            return { };
        }
        const pid_t pid = ((NSRunningApplication*)apps.firstObject).processIdentifier;
        NSArray* windows = [(NSArray*)CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID) autorelease];
        Window found;
        for (NSDictionary* info in windows) {
            CGRect rect;
            if ([info[(id)kCGWindowOwnerPID] intValue] != pid || [info[(id)kCGWindowLayer] intValue] != 0 || !CGRectMakeWithDictionaryRepresentation((CFDictionaryRef)info[(id)kCGWindowBounds], &rect) || rect.size.width < 600 || rect.size.height < 300) {
                continue;
            }
            if (found.id) {
                return { };
            }
            found = { [info[(id)kCGWindowNumber] unsignedIntValue], static_cast<int>(rect.size.width), static_cast<int>(rect.size.height) };
        }
        return found;
    }
}

static bool wait(MaaController* controller, MaaCtrlId id)
{
    if (MaaControllerWait(controller, id) != MaaStatus_Succeeded) {
        LogError << "MacNative controller action failed" << id;
        return false;
    }
    return true;
}

static double row_bright_fraction(const cv::Mat& image, int y)
{
    const int step = std::max(1, image.cols / 640);
    size_t bright = 0;
    size_t sampled = 0;
    for (int x = 0; x < image.cols; x += step) {
        const auto& pixel = image.at<cv::Vec3b>(y, x);
        bright += pixel[0] > 220 && pixel[1] > 220 && pixel[2] > 220;
        ++sampled;
    }
    return sampled == 0 ? 0.0 : static_cast<double>(bright) / sampled;
}

static int detect_title_bar_height(const cv::Mat& image)
{
    if (image.empty() || image.rows < 30) {
        return 0;
    }

    constexpr double BrightHeaderLimit = 0.85;
    if (row_bright_fraction(image, 0) > BrightHeaderLimit
        && row_bright_fraction(image, 1) > BrightHeaderLimit
        && row_bright_fraction(image, 2) > BrightHeaderLimit) {
        const int max_header_height = std::min(image.rows / 6, 120);
        for (int y = 3; y < max_header_height; ++y) {
            if (row_bright_fraction(image, y) < BrightHeaderLimit) {
                return y;
            }
        }
    }
    return 0;
}

} // namespace asst::mac_native

struct asst::MacNativeController::Impl {
    mutable std::mutex mutex;
    std::string bundle_id;
    std::unique_ptr<MaaController, decltype(&MaaControllerDestroy)> controller { nullptr, MaaControllerDestroy };
    mac_native::Window window;
    cv::Rect source;
    cv::Rect normalized;

    bool capture(cv::Mat& result)
    {
        const auto current = mac_native::find_window(bundle_id);
        if (!current.id) {
            LogWarn << "MacNative requires one visible game window" << bundle_id;
            return false;
        }
        if (!controller || window.id != current.id) {
            controller.reset(MaaMacOSControllerCreate(current.id, MaaMacOSScreencapMethod_ScreenCaptureKit, MaaMacOSInputMethod_Gesture));
            bool raw = true;
            if (!controller || !MaaControllerSetOption(controller.get(), MaaCtrlOption_ScreenshotUseRawSize, &raw, sizeof(raw)) || !mac_native::wait(controller.get(), MaaControllerPostConnection(controller.get()))) {
                controller.reset();
                return false;
            }
            window = current;
        }
        std::unique_ptr<MaaImageBuffer, decltype(&MaaImageBufferDestroy)> image(MaaImageBufferCreate(), MaaImageBufferDestroy);
        if (!image || !mac_native::wait(controller.get(), MaaControllerPostScreencap(controller.get())) || !MaaControllerCachedImage(controller.get(), image.get()) || MaaImageBufferType(image.get()) != CV_8UC3 || !MaaImageBufferGetRawData(image.get()) || MaaImageBufferWidth(image.get()) != current.width || MaaImageBufferHeight(image.get()) != current.height) {
            LogError << "MacNative could not capture the game window at its current size";
            return false;
        }
        cv::Mat raw(current.height, current.width, CV_8UC3, MaaImageBufferGetRawData(image.get()));
        const int top = mac_native::detect_title_bar_height(raw);
        const cv::Rect crop(0, top, raw.cols, raw.rows - top);
        const double scale = std::min(double(mac_native::Width) / crop.width, double(mac_native::Height) / crop.height);
        const cv::Size size(std::lround(crop.width * scale), std::lround(crop.height * scale));
        if (size.width < mac_native::Width * 0.95 || size.height < mac_native::Height * 0.95) {
            LogError << "MacNative game content aspect ratio differs from 16:9" << crop.width << crop.height;
            return false;
        }
        normalized = { (mac_native::Width - size.width) / 2, (mac_native::Height - size.height) / 2, size.width, size.height };
        result = cv::Mat::zeros(mac_native::Height, mac_native::Width, CV_8UC3);
        cv::resize(raw(crop), result(normalized), size, 0, 0, cv::INTER_AREA);
        source = crop;
        window = current;
        return true;
    }

    bool ready() const
    {
        return controller && !source.empty() && mac_native::find_window(bundle_id) == window;
    }

    std::optional<Point> map(Point p) const
    {
        if (!normalized.contains(cv::Point(p.x, p.y))) {
            return std::nullopt;
        }
        return Point { source.x + (p.x - normalized.x) * source.width / normalized.width, source.y + (p.y - normalized.y) * source.height / normalized.height };
    }
};

asst::MacNativeController::MacNativeController()
    : m_impl(std::make_unique<Impl>())
{
}

asst::MacNativeController::~MacNativeController() = default;

bool asst::MacNativeController::connect(const std::string&, const std::string& address, const std::string& config)
{
    std::scoped_lock lock(m_impl->mutex);
    m_impl->controller.reset();
    m_impl->source = { };
    if (address.empty() || config != "MacNative") {
        LogError << "MacNative requires a bundle identifier and the MacNative profile";
        return false;
    }
    m_impl->bundle_id = address;
    cv::Mat frame;
    for (int attempt = 0; attempt < 20; ++attempt) {
        if (m_impl->capture(frame)) {
            return true;
        }
        if (attempt < 19) {
            std::this_thread::sleep_for(std::chrono::milliseconds(500));
        }
    }
    return false;
}

bool asst::MacNativeController::inited() const noexcept
{
    std::scoped_lock lock(m_impl->mutex);
    return !m_impl->source.empty();
}

const std::string& asst::MacNativeController::get_uuid() const { return m_impl->bundle_id; }

size_t asst::MacNativeController::get_pipe_data_size() const noexcept { return 0; }

size_t asst::MacNativeController::get_version() const noexcept { return 0; }

bool asst::MacNativeController::screencap(cv::Mat& image, bool)
{
    std::scoped_lock lock(m_impl->mutex);
    m_impl->source = { };
    return m_impl->capture(image);
}

bool asst::MacNativeController::click(const Point& p)
{
    std::scoped_lock lock(m_impl->mutex);
    // Give the game time to settle after the screenshot that prompted the tap.
    // The original MacNative controller spent this time recapturing the window.
    constexpr auto PreTapDelay = std::chrono::milliseconds(100);
    std::this_thread::sleep_for(PreTapDelay);
    if (!m_impl->ready()) {
        return false;
    }

    // Tasks can intentionally tap the edge of the game canvas. The macOS window
    // may pad that edge or clip its corners, so inset explicit edge taps.
    constexpr int EdgeInset = 24;
    const auto& content = m_impl->normalized;
    Point target = p;
    if (p.x == 0 || p.x == mac_native::Width - 1) {
        target.x = std::clamp(p.x, content.x + EdgeInset, content.x + content.width - 1 - EdgeInset);
    }
    if (p.y == 0 || p.y == mac_native::Height - 1) {
        target.y = std::clamp(p.y, content.y + EdgeInset, content.y + content.height - 1 - EdgeInset);
    }
    const auto pos = m_impl->map(target);
    if (!pos) {
        LogWarn << __FUNCTION__ << "MacNative click outside game content" << p;
        return false;
    }

    // Preserve the original MacNative tap timing instead of the generic controller's 50 ms.
    constexpr auto TapHold = std::chrono::milliseconds(80);
    auto* controller = m_impl->controller.get();
    LogTrace << __FUNCTION__ << "MacNative click mapping" << p << *pos;
    const bool pressed = mac_native::wait(controller, MaaControllerPostTouchDown(controller, 0, pos->x, pos->y, 0));
    if (pressed) {
        std::this_thread::sleep_for(TapHold);
    }
    const bool released = mac_native::wait(controller, MaaControllerPostTouchUp(controller, 0));
    return pressed && released;
}

bool asst::MacNativeController::swipe(const Point& from, const Point& to, int duration, SwipeExtraDirection, double, double, bool)
{
    std::scoped_lock lock(m_impl->mutex);
    const auto start = m_impl->map(from);
    // Battle swipes may end on the outer edge of the normalized canvas.
    // Project that endpoint onto the last pixel of the visible game content.
    Point endpoint = to;
    const auto& content = m_impl->normalized;
    if (!content.empty() && to.x >= 0 && to.x <= mac_native::Width && to.y >= 0 && to.y <= mac_native::Height) {
        endpoint.x = std::clamp(to.x, content.x, content.x + content.width - 1);
        endpoint.y = std::clamp(to.y, content.y, content.y + content.height - 1);
    }
    const auto end = m_impl->map(endpoint);
    if (!start || !end) {
        LogWarn << __FUNCTION__ << "MacNative swipe outside game content" << from << to;
        return false;
    }
    if (!m_impl->ready()) {
        return false;
    }

    constexpr auto MoveInterval = std::chrono::milliseconds(10);
    constexpr auto EndHold = std::chrono::milliseconds(400);
    const auto move_duration = std::chrono::milliseconds(duration > 0 ? duration : 650);
    auto* controller = m_impl->controller.get();
    bool moved = mac_native::wait(controller, MaaControllerPostTouchDown(controller, 0, start->x, start->y, 0));
    const auto begin = std::chrono::steady_clock::now();
    for (auto elapsed = std::min(MoveInterval, move_duration); moved; elapsed = std::min(elapsed + MoveInterval, move_duration)) {
        std::this_thread::sleep_until(begin + elapsed);
        const double progress = static_cast<double>(elapsed.count()) / move_duration.count();
        const auto x = static_cast<int>(std::lround(std::lerp(start->x, end->x, progress)));
        const auto y = static_cast<int>(std::lround(std::lerp(start->y, end->y, progress)));
        moved = mac_native::wait(controller, MaaControllerPostTouchMove(controller, 0, x, y, 0));
        if (elapsed == move_duration) {
            break;
        }
    }
    // Keep the contact at the endpoint before releasing so the game does not fling the list.
    if (moved) {
        std::this_thread::sleep_for(EndHold);
    }
    const bool released = mac_native::wait(controller, MaaControllerPostTouchUp(controller, 0));
    return moved && released;
}

bool asst::MacNativeController::start_game(const std::string&)
{
    std::scoped_lock lock(m_impl->mutex);
    return m_impl->controller && mac_native::wait(m_impl->controller.get(), MaaControllerPostStartApp(m_impl->controller.get(), m_impl->bundle_id.c_str()));
}

bool asst::MacNativeController::stop_game(const std::string&)
{
    std::scoped_lock lock(m_impl->mutex);
    return m_impl->controller && mac_native::wait(m_impl->controller.get(), MaaControllerPostStopApp(m_impl->controller.get(), m_impl->bundle_id.c_str()));
}

bool asst::MacNativeController::input(const std::string&) { return false; }

bool asst::MacNativeController::inject_input_event(const InputEvent&) { return false; }

bool asst::MacNativeController::press_esc() { return false; }

asst::ControlFeat::Feat asst::MacNativeController::support_features() const noexcept { return ControlFeat::NONE; }

std::pair<int, int> asst::MacNativeController::get_screen_res() const noexcept { return inited() ? std::pair { mac_native::Width, mac_native::Height } : std::pair { 0, 0 }; }

void asst::MacNativeController::back_to_home() noexcept { }
#endif
