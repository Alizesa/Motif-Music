package com.alizesa.motif.lyrics;

import android.app.Activity;
import android.content.Intent;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Insets;
import android.graphics.LightingColorFilter;
import android.graphics.Paint;
import android.graphics.Path;
import android.graphics.PixelFormat;
import android.graphics.Rect;
import android.hardware.input.InputManager;
import android.net.Uri;
import android.os.Build;
import android.provider.Settings;
import android.util.DisplayMetrics;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewConfiguration;
import android.view.WindowInsets;
import android.view.WindowManager;
import android.view.WindowMetrics;
import io.flutter.plugin.common.BinaryMessenger;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import java.nio.ByteBuffer;
import java.util.HashMap;
import java.util.Map;

/** A real system overlay. Only a user-initiated switch opens the OS permission panel. */
public final class DesktopLyricBridge implements MethodChannel.MethodCallHandler {
  private static final int PERMISSION_REQUEST = 0x4D4C;
  private final Activity activity;
  private final WindowManager windows;
  private final MethodChannel channel;
  private MethodChannel.Result permissionResult;
  private MaskView overlay;
  private WindowManager.LayoutParams params;
  // Horizontal lyrics retain their center as the mask width changes after a drag.
  // Vertical lyrics retain their left edge, as before. Both retain their top edge.
  private int frame = -1, savedAnchorX, savedY;
  private boolean moved, vertical;

  public DesktopLyricBridge(Activity activity, BinaryMessenger messenger) {
    this.activity = activity;
    windows = activity.getWindowManager();
    channel = new MethodChannel(messenger, "motif/desktop_lyrics");
    channel.setMethodCallHandler(this);
  }
  private boolean permitted() {
    return Settings.canDrawOverlays(activity);
  }
  @Override
  public void onMethodCall(MethodCall call, MethodChannel.Result result) {
    try {
      switch (call.method) {
        case "permission":
          result.success(permitted());
          return;
        case "requestPermission":
          if (permitted()) {
            result.success(true);
            return;
          }
          if (permissionResult != null) {
            result.error("busy", "Permission request pending", null);
            return;
          }
          permissionResult = result;
          activity.startActivityForResult(new Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                                              Uri.parse("package:" + activity.getPackageName())),
              PERMISSION_REQUEST);
          return;
        case "display":
          Rect area = available();
          Map<String, Object> metrics = new HashMap<>();
          metrics.put("width", area.width());
          metrics.put("height", area.height());
          metrics.put("scale", (double) activity.getResources().getDisplayMetrics().density);
          result.success(metrics);
          return;
        case "hide":
          hide();
          result.success(null);
          return;
        case "present":
        case "highlight":
          if (!permitted()) {
            hide();
            result.error("permission", "Overlay permission required", null);
            return;
          }
          int id = call.<Number>argument("id").intValue();
          int[] rects = call.argument("rects");
          if (rects == null || rects.length % 4 != 0 || rects.length > 16384)
            throw new IllegalArgumentException();
          if (call.method.equals("present"))
            present(call, id, rects);
          else if (id == frame && overlay != null)
            overlay.highlight(rects);
          result.success(null);
          return;
        default:
          result.notImplemented();
      }
    } catch (RuntimeException e) {
      if (permissionResult == result)
        permissionResult = null;
      hide();
      result.error("overlay", "Desktop lyrics unavailable", null);
    }
  }
  public boolean onActivityResult(int code) {
    if (code != PERMISSION_REQUEST)
      return false;
    MethodChannel.Result pending = permissionResult;
    permissionResult = null;
    if (pending != null)
      pending.success(permitted());
    return true;
  }
  public void displayChanged() {
    channel.invokeMethod("displayChanged", null);
  }
  @SuppressWarnings("deprecation")
  private Rect available() {
    if (Build.VERSION.SDK_INT >= 30) {
      WindowMetrics metrics = windows.getMaximumWindowMetrics();
      Rect bounds = metrics.getBounds();
      Insets bars = metrics.getWindowInsets().getInsetsIgnoringVisibility(
          WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
      return new Rect(0, 0, Math.max(1, bounds.width() - bars.left - bars.right),
          Math.max(1, bounds.height() - bars.top - bars.bottom));
    }
    DisplayMetrics metrics = new DisplayMetrics();
    windows.getDefaultDisplay().getMetrics(metrics);
    return new Rect(0, 0, metrics.widthPixels, metrics.heightPixels);
  }
  private void position(int x, int y) {
    Rect a = available();
    params.x = Math.max(0, Math.min(x, a.width() - params.width));
    params.y = Math.max(0, Math.min(y, a.height() - params.height));
  }
  @SuppressWarnings("deprecation")
  private void present(MethodCall call, int id, int[] rects) {
    int w = call.<Number>argument("width").intValue(),
        h = call.<Number>argument("height").intValue();
    byte[] bytes = call.argument("pixels");
    if (w < 1 || h < 1 || w > 2048 || h > 2048 || w * h > 1024 * 1024 || bytes == null
        || bytes.length != w * h * 4)
      throw new IllegalArgumentException();
    boolean side = Boolean.TRUE.equals(call.argument("vertical"));
    if (side != vertical) {
      moved = false;
      vertical = side;
    }
    boolean adding = overlay == null;
    if (adding) {
      overlay = new MaskView();
      int type = Build.VERSION.SDK_INT >= 26 ? WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
                                             : WindowManager.LayoutParams.TYPE_PHONE;
      params = new WindowManager.LayoutParams(w, h, type,
          WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE
              | WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL,
          PixelFormat.TRANSLUCENT);
      params.gravity = Gravity.TOP | Gravity.LEFT;
      params.setTitle("Motif Desktop Lyrics");
    }
    Bitmap bitmap = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888);
    bitmap.setDensity(Bitmap.DENSITY_NONE);
    bitmap.copyPixelsFromBuffer(ByteBuffer.wrap(bytes)); // Flutter premultiplied RGBA8888
    overlay.bitmap = bitmap;
    overlay.highlight(rects);
    params.width = w;
    params.height = h;
    params.alpha = Math.max(20, Math.min(100, call.<Number>argument("opacity").intValue())) / 100f;
    if (Boolean.TRUE.equals(call.argument("locked"))) {
      overlay.cancelPress();
      params.flags |= WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE;
      // Android 12+ blocks touches through overlays above the system opacity limit.
      if (Build.VERSION.SDK_INT >= 31) {
        InputManager input = activity.getSystemService(InputManager.class);
        params.alpha = Math.min(params.alpha, input.getMaximumObscuringOpacityForTouch());
      }
    } else {
      params.flags &= ~WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE;
    }
    Rect a = available();
    int margin = Math.round(24 * activity.getResources().getDisplayMetrics().density);
    position(moved ? savedAnchorX - (side ? 0 : w / 2)
            : side ? a.width() - w - margin
                   : (a.width() - w) / 2,
        moved      ? savedY
            : side ? (a.height() - h) / 2
                   : a.height() - h - 2 * margin);
    if (adding)
      windows.addView(overlay, params);
    else
      windows.updateViewLayout(overlay, params);
    frame = id;
  }
  private final class MaskView extends View {
    Bitmap bitmap;
    final Paint normal = new Paint(), sung = new Paint();
    final Path clip = new Path();
    final int slop = ViewConfiguration.get(activity).getScaledTouchSlop();
    boolean pressed, dragging;
    final Runnable requestLock = () -> {
      if (!pressed || dragging || overlay != this) return;
      pressed = false;
      channel.invokeMethod("lockRequested", null);
    };
    float downX, downY;
    int originX, originY;
    MaskView() {
      super(activity);
      sung.setColorFilter(new LightingColorFilter(0xff07c556, 0));
      setFocusable(false);
    }
    void highlight(int[] r) {
      clip.rewind();
      for (int i = 0; i < r.length; i += 4) {
        int l = Math.max(0, r[i]), t = Math.max(0, r[i + 1]),
            right = Math.min(bitmap.getWidth(), r[i + 2]),
            bottom = Math.min(bitmap.getHeight(), r[i + 3]);
        if (l < right && t < bottom)
          clip.addRect(l, t, right, bottom, Path.Direction.CW);
      }
      invalidate();
    }
    @SuppressWarnings("deprecation") // Region.Op.DIFFERENCE is required on API 24–25.
    @Override
    protected void onDraw(Canvas c) {
      if (bitmap == null)
        return;
      // Draw disjoint parts so tinting does not double the alpha of antialiased edges.
      if (clip.isEmpty()) {
        c.drawBitmap(bitmap, 0, 0, normal);
        return;
      }
      c.save();
      if (Build.VERSION.SDK_INT >= 26)
        c.clipOutPath(clip);
      else
        c.clipPath(clip, android.graphics.Region.Op.DIFFERENCE);
      c.drawBitmap(bitmap, 0, 0, normal);
      c.restore();
      c.save();
      c.clipPath(clip);
      c.drawBitmap(bitmap, 0, 0, sung);
      c.restore();
    }
    void cancelPress() {
      removeCallbacks(requestLock);
      pressed = false;
      dragging = false;
    }
    @Override
    public boolean onTouchEvent(MotionEvent event) {
      if (overlay != this || (params.flags & WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE) != 0)
        return false;
      switch (event.getActionMasked()) {
        case MotionEvent.ACTION_DOWN:
          cancelPress();
          downX = event.getRawX();
          downY = event.getRawY();
          originX = params.x;
          originY = params.y;
          pressed = true;
          postDelayed(requestLock, ViewConfiguration.getLongPressTimeout());
          return true;
        case MotionEvent.ACTION_MOVE:
          if (!pressed) return true;
          float dx = event.getRawX() - downX, dy = event.getRawY() - downY;
          if (!dragging) {
            if (dx * dx + dy * dy <= slop * slop) return true;
            removeCallbacks(requestLock);
            dragging = true;
          }
          position(originX + Math.round(dx), originY + Math.round(dy));
          savedAnchorX = params.x + (vertical ? 0 : params.width / 2);
          savedY = params.y;
          moved = true;
          try {
            windows.updateViewLayout(this, params);
          } catch (RuntimeException e) {
            hide();
            displayChanged(); // Recheck the host before showing another frame.
          }
          return true;
        case MotionEvent.ACTION_UP:
          if (pressed && !dragging) performClick();
          cancelPress();
          return true;
        case MotionEvent.ACTION_CANCEL:
        case MotionEvent.ACTION_POINTER_DOWN:
          cancelPress();
          return true;
        default:
          return true;
      }
    }
    @Override
    public boolean performClick() {
      super.performClick();
      return true;
    }
  }
  private void hide() {
    if (overlay != null) {
      overlay.cancelPress();
      try {
        windows.removeViewImmediate(overlay);
      } catch (RuntimeException ignored) { /* Already removed or permission revoked. */
      }
      overlay.bitmap = null;
      overlay = null;
    }
    params = null;
    frame = -1;
  }
  public void close() {
    channel.setMethodCallHandler(null);
    hide();
    if (permissionResult != null) {
      permissionResult.success(false);
      permissionResult = null;
    }
  }
}
