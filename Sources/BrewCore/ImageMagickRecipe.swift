import Foundation

extension Brew {
    static let magickRecipeName = "dbbrew-imagemagick@7.1.2.38"

    // The normal ImageMagick formula pulls in a large codec dependency tree.
    // If that would upgrade installed kegs, build just the Wand/Core libraries
    // with private, statically linked codecs. Brew verifies every archive.
    func magickSource() throws -> LocalRecipe? {
        guard let pkg = library("pkgconf", series: nil, files: ["bin/pkg-config"], executable: "bin/pkg-config")
        else { return nil }
        let tool = try Self.buildPath(pkg)
        let ruby = #"""
        class DbbrewImagemagickAT71238 < Formula
          homepage "https://imagemagick.org/"
          url "https://github.com/ImageMagick/ImageMagick/releases/download/7.1.2-38/ImageMagick-7.1.2-38.tar.xz"
          version "7.1.2-38"
          sha256 "5e0a1e8bee1cf891e543e79c14e2f5debd44a40fe6badf6ae4471fdb20581038"
          keg_only "for DB Brew Server's Imagick extension"

          resource "jpeg" do
            url "https://www.ijg.org/files/jpegsrc.v10.tar.gz"
            mirror "https://mirrors.tuna.tsinghua.edu.cn/macports/distfiles/jpeg/jpegsrc.v10.tar.gz"
            sha256 "8b9eaa13242690ebd03e1728ab1edf97a81a78ed6e83624d493655f31ac95ab5"
          end

          resource "libpng" do
            url "https://downloads.sourceforge.net/project/libpng/libpng16/1.6.59/libpng-1.6.59.tar.xz"
            mirror "https://mirrors.tuna.tsinghua.edu.cn/macports/distfiles/libpng/libpng-1.6.59.tar.xz"
            sha256 "d80dd2a38a37f803cb9b6ac7b14bd6e74ddc3b654780a8380bdf93523fdb4389"
          end

          resource "webp" do
            url "https://storage.googleapis.com/downloads.webmproject.org/releases/webp/libwebp-1.6.0.tar.gz"
            sha256 "e4ab7009bf0629fd11982d4c2aa83964cf244cffba7347ecd39019a9e38c4564"
          end

          resource "freetype" do
            url "https://downloads.sourceforge.net/project/freetype/freetype2/2.15.0/freetype-2.15.0.tar.xz"
            mirror "https://mirrors.tuna.tsinghua.edu.cn/macports/distfiles/freetype/freetype-2.15.0.tar.xz"
            sha256 "93cd47eb719c325107f2d3cf087d06299e944c3b48a40b55537302304dea1dd5"
          end

          def install
            ENV.prepend_path "PATH", "\#(tool)/bin"
            ENV["PKG_CONFIG"] = "\#(tool)/bin/pkg-config"
            codecs = buildpath/"codecs"
            ENV.prepend_path "PKG_CONFIG_PATH", codecs/"lib/pkgconfig"
            {
              "jpeg" => [],
              "libpng" => [],
              "webp" => %w[--disable-gl --disable-sdl --disable-libwebpextras --disable-png --disable-jpeg --disable-tiff --disable-gif],
              "freetype" => %w[--without-harfbuzz --without-brotli --without-bzip2 --without-png],
            }.each do |name, options|
              resource(name).stage do
                system "./configure", "--prefix=#{codecs}", "--disable-shared", "--enable-static", "--with-pic", *options
                system "make"
                system "make", "install"
              end
            end

            ENV.prepend_path "HOMEBREW_INCLUDE_PATHS", codecs/"include"
            ENV.prepend_path "HOMEBREW_LIBRARY_PATHS", codecs/"lib"
            ENV.append "CPPFLAGS", "-I#{codecs}/include"
            ENV.append "LDFLAGS", "-L#{codecs}/lib"
            system "./configure", "--prefix=#{prefix}", "--disable-static", "--disable-openmp",
                   "--without-modules", "--without-magick-plus-plus", "--without-utilities", "--without-x",
                   "--without-fontconfig", "--without-heic", "--without-jxl", "--without-lcms", "--without-lzma",
                   "--without-tiff", "--without-zstd", "--without-openjp2", "--without-pango", "--without-openexr",
                   "--without-xml", "--without-raw", "--without-lqr", "--without-djvu", "--without-raqm",
                   "--without-jbig", "--without-zip", "--with-jpeg=yes", "--with-png=yes", "--with-webp=yes",
                   "--with-freetype=yes"
            system "make"
            system "make", "install"
          end
        end

        """#
        return LocalRecipe(package: "imagemagick", name: Self.magickRecipeName, version: "7.1.2-38", ruby: ruby)
    }
}
