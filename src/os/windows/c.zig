//! Authoritative Windows SDK declarations used by the native application and
//! Direct3D renderer. Keeping one import gives HWND and COM interfaces a single
//! Zig type identity across those layers.

pub const c = @cImport({
    @cDefine("WIN32_LEAN_AND_MEAN", "1");
    @cDefine("NOMINMAX", "1");
    @cDefine("UNICODE", "1");
    @cDefine("_UNICODE", "1");
    @cDefine("CINTERFACE", "1");

    @cInclude("windows.h");
    @cInclude("commctrl.h");
    @cInclude("shellapi.h");
    @cInclude("oleacc.h");
    @cInclude("msctf.h");
    @cInclude("textstor.h");
    @cInclude("UIAutomationCore.h");
    @cInclude("UIAutomationCoreApi.h");
    @cInclude("UIAutomationClient.h");
    @cInclude("d3d11.h");
    @cInclude("dxgi1_3.h");
    @cInclude("d3dcompiler.h");
});

test {
    _ = c.AttachConsole;
    _ = c.WaitForMultipleObjects;
    _ = c.RegisterClassExW;
    _ = c.InitCommonControlsEx;
    _ = c.SetWindowSubclass;
    _ = c.AccessibleObjectFromWindow;
    _ = c.ITfThreadMgr;
    _ = c.ITextStoreACP;
    _ = c.ITextRangeProvider;
    _ = c.IRawElementProviderAdviseEvents;
    _ = c.IID_IRawElementProviderAdviseEvents;
    _ = c.UiaReturnRawElementProvider;
    _ = c.UiaClientsAreListening;
    _ = c.UiaRaiseAutomationEvent;
    _ = c.UiaRaiseNotificationEvent;
    _ = c.UIA_Text_TextChangedEventId;
    _ = c.UIA_Text_TextSelectionChangedEventId;
    _ = c.UIA_LayoutInvalidatedEventId;
    _ = c.UIA_NotificationEventId;
    _ = c.UIA_LiveSettingPropertyId;
    _ = c.ProviderOptions_UseComThreading;
    _ = c.IUIAutomation;
    _ = c.IUIAutomation5;
    _ = c.IUIAutomationEventHandler;
    _ = c.IUIAutomationNotificationEventHandler;
    _ = c.IUIAutomationTextPattern;
    _ = c.IUIAutomationTextRange;
    _ = c.IID_IUIAutomation5;
    _ = c.IID_IUIAutomationEventHandler;
    _ = c.IID_IUIAutomationNotificationEventHandler;
    _ = c.IID_IUIAutomationTextPattern;
    _ = c.CLSID_CUIAutomation8;
    _ = c.D3D11CreateDevice;
    _ = c.D3DCompile;
}
