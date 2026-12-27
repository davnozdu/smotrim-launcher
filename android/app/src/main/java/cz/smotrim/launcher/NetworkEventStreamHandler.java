package cz.smotrim.launcher;

import android.content.Context;
import android.content.IntentFilter;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.telephony.PhoneStateListener;
import android.telephony.TelephonyManager;

import androidx.annotation.NonNull;
import androidx.annotation.RequiresApi;

import java.util.Map;
import java.util.Objects;

import io.flutter.plugin.common.EventChannel;

public class NetworkEventStreamHandler implements EventChannel.StreamHandler
{
    private final ConnectivityManager _connectivityManager;
    private final Context _context;
    private final Handler _handler;

    private PhoneStateListenerImpl _phoneStateListener;

    private ConnectivityManager.NetworkCallback _networkCallback;
    private NetworkChangeReceiver _networkChangeReceiver;

    public NetworkEventStreamHandler(Context context)
    {
        _connectivityManager = (ConnectivityManager) context.getSystemService(Context.CONNECTIVITY_SERVICE);
        _context = context;
        _handler = new Handler(Looper.getMainLooper());
    }

    @Override
    public void onListen(Object arguments, EventChannel.EventSink events) {
        // A second listen without a cancel would leak the first registration.
        onCancel(null);
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                _networkCallback = new NetworkCallbackImplApi31(events, null);
                _connectivityManager.registerDefaultNetworkCallback(_networkCallback, _handler);
            }
            else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                _networkCallback = new NetworkCallbackImpl(events, null);
                _connectivityManager.registerDefaultNetworkCallback(_networkCallback, _handler);
            }
            else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                _networkCallback = new NetworkCallbackImpl(events, _handler);
                _connectivityManager.registerDefaultNetworkCallback(_networkCallback);
            }
            else {
                _networkChangeReceiver = new NetworkChangeReceiver(events);
                IntentFilter filter = new IntentFilter(ConnectivityManager.CONNECTIVITY_ACTION);
                _context.registerReceiver(_networkChangeReceiver, filter);
            }
        }
        catch (RuntimeException e) {
            e.printStackTrace();
        }
    }

    @Override
    public void onCancel(Object arguments) {
        // Registration in onListen can fail, leaving these null; unregistering a
        // null callback (or a receiver that was never registered) throws.
        try {
            if (_networkCallback != null) {
                _connectivityManager.unregisterNetworkCallback(_networkCallback);
                // The telephony listener it may have registered on a cellular
                // network outlived the callback, holding the dead event sink.
                if (_networkCallback instanceof NetworkCallbackImpl callback) {
                    callback.releaseTelephony();
                }
                _networkCallback = null;
            }
            if (_networkChangeReceiver != null) {
                _context.unregisterReceiver(_networkChangeReceiver);
                _networkChangeReceiver = null;
            }
        }
        catch (RuntimeException e) {
            e.printStackTrace();
        }
    }

    private class NetworkCallbackImpl extends ConnectivityManager.NetworkCallback
    {
        protected final EventChannel.EventSink    _eventSink;
        protected final Handler                   _handler;

        public NetworkCallbackImpl(EventChannel.EventSink eventSink, Handler handler)
        {
            _eventSink = eventSink;
            _handler = handler;
        }

        protected void postEvent(Map<String, Object> map)
        {
            if (_handler != null) {
                _handler.post(() -> _eventSink.success(map));
            }
            else {
                _eventSink.success(map);
            }
        }

        void releaseTelephony() {
            if (_phoneStateListener != null) {
                try {
                    TelephonyManager manager = (TelephonyManager) _context.getSystemService(Context.TELEPHONY_SERVICE);
                    //noinspection deprecation
                    manager.listen(_phoneStateListener, PhoneStateListener.LISTEN_NONE);
                } catch (RuntimeException e) {
                    e.printStackTrace();
                }
                _phoneStateListener = null;
            }
        }

        @Override
        public void onAvailable(@NonNull Network network) {
            Map<String, Object> map = NetworkUtils.getNetworkInformation(_context, network);
            postEvent(new java.util.HashMap<String, Object>() {{ put("name", "NETWORK_AVAILABLE"); put("arguments", map); }});
        }

        @Override
        public void onCapabilitiesChanged(@NonNull Network network, @NonNull NetworkCapabilities networkCapabilities) {
            Map<String, Object> map = NetworkUtils.getNetworkCapabilitiesInformation(_context, networkCapabilities);

            if (Objects.equals(map.get(NetworkUtils.KEY_NETWORK_TYPE), NetworkUtils.NETWORK_TYPE_CELLULAR)) {
                TelephonyManager manager = (TelephonyManager) _context.getSystemService(Context.TELEPHONY_SERVICE);

                if (_phoneStateListener == null) {
                    _phoneStateListener = new PhoneStateListenerImpl(_eventSink);
                    //noinspection deprecation
                    manager.listen(_phoneStateListener, PhoneStateListener.LISTEN_DATA_CONNECTION_STATE);
                }
            }

            postEvent(new java.util.HashMap<String, Object>() {{ put("name", "CAPABILITIES_CHANGED"); put("arguments", map); }});
        }

        @Override
        public void onLost(@NonNull Network network) {
            if (_phoneStateListener != null) {
                TelephonyManager manager = (TelephonyManager) _context.getSystemService(Context.TELEPHONY_SERVICE);
                //noinspection deprecation
                manager.listen(_phoneStateListener, PhoneStateListener.LISTEN_NONE);
                _phoneStateListener = null;
            }

            Network activeNetwork = _connectivityManager.getActiveNetwork();
            if (activeNetwork == null) {
                postEvent(new java.util.HashMap<String, Object>() {{ put("name", "NETWORK_UNAVAILABLE"); }});
            } else {
                Map<String, Object> map = NetworkUtils.getNetworkInformation(_context, activeNetwork);
                postEvent(new java.util.HashMap<String, Object>() {{ put("name", "CAPABILITIES_CHANGED"); put("arguments", map); }});
            }
        }
    }

    @RequiresApi(Build.VERSION_CODES.S)
    private class NetworkCallbackImplApi31 extends NetworkCallbackImpl
    {
        private TelephonyCallbackImpl _telephonyCallback;

        public NetworkCallbackImplApi31(EventChannel.EventSink eventSink, Handler handler)
        {
            super(eventSink, handler);
        }

        @Override
        void releaseTelephony() {
            super.releaseTelephony();
            if (_telephonyCallback != null) {
                try {
                    TelephonyManager manager = (TelephonyManager) _context.getSystemService(Context.TELEPHONY_SERVICE);
                    manager.unregisterTelephonyCallback(_telephonyCallback);
                } catch (RuntimeException e) {
                    e.printStackTrace();
                }
                _telephonyCallback = null;
            }
        }

        @Override
        public void onAvailable(@NonNull Network network) {
            Map<String, Object> map = NetworkUtils.getNetworkInformation(_context, network);
            postEvent(new java.util.HashMap<String, Object>() {{ put("name", "NETWORK_AVAILABLE"); put("arguments", map); }});
        }

        @Override
        public void onCapabilitiesChanged(@NonNull Network network, @NonNull NetworkCapabilities networkCapabilities) {
            Map<String, Object> map = NetworkUtils.getNetworkCapabilitiesInformation(_context, networkCapabilities);

            if (Objects.equals(map.get(NetworkUtils.KEY_NETWORK_TYPE), NetworkUtils.NETWORK_TYPE_CELLULAR)) {
                TelephonyManager manager = (TelephonyManager) _context.getSystemService(Context.TELEPHONY_SERVICE);

                if (_telephonyCallback == null) {
                    _telephonyCallback = new TelephonyCallbackImpl(_eventSink);
                    try {
                        manager.registerTelephonyCallback(_context.getMainExecutor(), _telephonyCallback);
                    } catch (SecurityException ignored) { }
                }
            }

            postEvent(new java.util.HashMap<String, Object>() {{ put("name", "CAPABILITIES_CHANGED"); put("arguments", map); }});
        }

        @Override
        public void onLost(@NonNull Network network) {
            if (_telephonyCallback != null) {
                TelephonyManager manager = (TelephonyManager) _context.getSystemService(Context.TELEPHONY_SERVICE);
                manager.unregisterTelephonyCallback(_telephonyCallback);
                _telephonyCallback = null;
            }

            Network activeNetwork = _connectivityManager.getActiveNetwork();
            if (activeNetwork == null) {
                postEvent(new java.util.HashMap<String, Object>() {{ put("name", "NETWORK_UNAVAILABLE"); }});
            } else {
                Map<String, Object> map = NetworkUtils.getNetworkInformation(_context, activeNetwork);
                postEvent(new java.util.HashMap<String, Object>() {{ put("name", "CAPABILITIES_CHANGED"); put("arguments", map); }});
            }
        }
    }
}


