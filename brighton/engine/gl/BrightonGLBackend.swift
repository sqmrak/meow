import Foundation

public typealias BrightonGLCreateFunction = @convention(c) (UInt32, UnsafeMutablePointer<UInt32>?) -> Int32
public typealias BrightonGLContextFunction = @convention(c) (UInt32) -> Int32
public typealias BrightonGLErrorFunction = @convention(c) (UInt32, UInt32) -> Int32
public typealias BrightonGLStringFunction = @convention(c) (UInt32, UInt32, UnsafeMutablePointer<CChar>?, UInt32, UnsafeMutablePointer<UInt32>?) -> Int32
public typealias BrightonGLImageBindFunction = @convention(c) (UInt32, UInt32, UInt32, UInt32, UnsafeMutablePointer<UInt32>?) -> Int32
public typealias BrightonGLImageUploadFunction = @convention(c) (UInt32, UInt32, UnsafePointer<UInt8>?, UInt32, UInt32, UInt32, Int32) -> Int32
public typealias BrightonGLImageReadFunction = @convention(c) (UInt32, UInt32, UnsafeMutablePointer<UInt8>?, UInt32, UInt32, UInt32, Int32) -> Int32
public typealias BrightonGLImagePresentFunction = @convention(c) (UInt32, UInt32) -> Int32
public typealias BrightonGLDrawableFunction = @convention(c) (UInt32, UInt32, UInt32, UInt32, UInt32) -> Int32

/// the host's GL implementation as the ios driver reaches it, see
/// `app/native/brighton_ios_gl.h`. Every call belongs to the emulation thread
public struct BrightonGLBackend {
    let create: BrightonGLCreateFunction
    let destroy: BrightonGLContextFunction
    let error: BrightonGLErrorFunction
    let arity: BrightonGLContextFunction
    let string: BrightonGLStringFunction
    let execute: BrightonGLExecuteFunction
    let imageBind: BrightonGLImageBindFunction
    let imageUpload: BrightonGLImageUploadFunction
    let imagePresent: BrightonGLImagePresentFunction
    let drawable: BrightonGLDrawableFunction
    let imageRead: BrightonGLImageReadFunction
}
