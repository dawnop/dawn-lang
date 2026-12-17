cuda_tile.module @m {
  entry @rope_interleaved_f16_wide(%arg0: tile<ptr<f16>>, %arg1: tile<ptr<f32>>, %arg2: tile<ptr<f32>>, %arg3: tile<i32>, %arg4: tile<ptr<f16>>) {
    %0 = make_token : token
    %1 = constant <i32: 0> : tile<i32>
    %2 = assume div_by<16>, %arg0 : tile<ptr<f16>>
    %3 = make_tensor_view %2, shape = [8, 64, 256], strides = [16384, 256, 1] : tensor_view<8x64x256xf16, strides=[16384, 256, 1]>
    %4 = make_partition_view %3 : partition_view<tile=(1x64x256), padding_value = zero, tensor_view<8x64x256xf16, strides=[16384, 256, 1]>, dim_map=[0, 1, 2]>
    %5, %6, %7 = get_tile_block_id : tile<i32>
    %8, %9, %10 = get_tile_block_id : tile<i32>
    %11, %12, %13 = get_tile_block_id : tile<i32>
    %14, %15 = load_view_tko weak %4[%5, %9, %13] token=%0 : partition_view<tile=(1x64x256), padding_value = zero, tensor_view<8x64x256xf16, strides=[16384, 256, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> tile<1x64x256xf16>, token
    %16 = reshape %14 : tile<1x64x256xf16> -> tile<64x256xf16>
    %17 = ftof %16 rounding<nearest_even> : tile<64x256xf16> -> tile<64x256xf32>
    %18 = reshape %17 : tile<64x256xf32> -> tile<64x128x2xf32>
    %19 = extract %18[%1, %1, %1] : tile<64x128x2xf32> -> tile<64x128x1xf32>
    %20 = constant <i32: 1> : tile<i32>
    %21 = extract %18[%1, %1, %20] : tile<64x128x2xf32> -> tile<64x128x1xf32>
    %22 = constant <i32: 0> : tile<i32>
    %23 = assume div_by<16>, %arg1 : tile<ptr<f32>>
    %24 = offset %23, %22 : tile<ptr<f32>>, tile<i32> -> tile<ptr<f32>>
    %25 = make_tensor_view %24, shape = [256, 128], strides = [128, 1] : tensor_view<256x128xf32, strides=[128, 1]>
    %26 = make_strided_view %25 : strided_view<tile=(64x128), traversal_strides=[1, 128], padding_value = zero, tensor_view<256x128xf32, strides=[128, 1]>, dim_map=[0, 1]>
    %27, %28, %29 = get_tile_block_id : tile<i32>
    %30 = constant <i32: 64> : tile<i32>
    %31 = muli %28, %30 : tile<i32>
    %32 = addi %31, %arg3 : tile<i32>
    %33, %34 = load_view_tko weak %26[%32, %22] token=%0 : strided_view<tile=(64x128), traversal_strides=[1, 128], padding_value = zero, tensor_view<256x128xf32, strides=[128, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<64x128xf32>, token
    %35 = constant <i32: 0> : tile<i32>
    %36 = assume div_by<16>, %arg2 : tile<ptr<f32>>
    %37 = offset %36, %35 : tile<ptr<f32>>, tile<i32> -> tile<ptr<f32>>
    %38 = make_tensor_view %37, shape = [256, 128], strides = [128, 1] : tensor_view<256x128xf32, strides=[128, 1]>
    %39 = make_strided_view %38 : strided_view<tile=(64x128), traversal_strides=[1, 128], padding_value = zero, tensor_view<256x128xf32, strides=[128, 1]>, dim_map=[0, 1]>
    %40, %41, %42 = get_tile_block_id : tile<i32>
    %43 = constant <i32: 64> : tile<i32>
    %44 = muli %41, %43 : tile<i32>
    %45 = addi %44, %arg3 : tile<i32>
    %46, %47 = load_view_tko weak %39[%45, %35] token=%0 : strided_view<tile=(64x128), traversal_strides=[1, 128], padding_value = zero, tensor_view<256x128xf32, strides=[128, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<64x128xf32>, token
    %48 = reshape %33 : tile<64x128xf32> -> tile<64x128x1xf32>
    %49 = reshape %46 : tile<64x128xf32> -> tile<64x128x1xf32>
    %50 = mulf %19, %48 rounding<nearest_even> : tile<64x128x1xf32>
    %51 = mulf %21, %49 rounding<nearest_even> : tile<64x128x1xf32>
    %52 = subf %50, %51 rounding<nearest_even> : tile<64x128x1xf32>
    %53 = mulf %19, %49 rounding<nearest_even> : tile<64x128x1xf32>
    %54 = mulf %21, %48 rounding<nearest_even> : tile<64x128x1xf32>
    %55 = addf %53, %54 rounding<nearest_even> : tile<64x128x1xf32>
    %56 = cat %52, %55 dim = 2 : tile<64x128x1xf32>, tile<64x128x1xf32> -> tile<64x128x2xf32>
    %57 = reshape %56 : tile<64x128x2xf32> -> tile<64x256xf32>
    %58 = ftof %57 rounding<nearest_even> : tile<64x256xf32> -> tile<64x256xf16>
    %59 = reshape %58 : tile<64x256xf16> -> tile<1x64x256xf16>
    %60 = assume div_by<16>, %arg4 : tile<ptr<f16>>
    %61 = make_tensor_view %60, shape = [8, 64, 256], strides = [16384, 256, 1] : tensor_view<8x64x256xf16, strides=[16384, 256, 1]>
    %62 = make_partition_view %61 : partition_view<tile=(1x64x256), padding_value = zero, tensor_view<8x64x256xf16, strides=[16384, 256, 1]>, dim_map=[0, 1, 2]>
    %63 = store_view_tko weak %59, %62[%5, %9, %13] token=%0 : tile<1x64x256xf16>, partition_view<tile=(1x64x256), padding_value = zero, tensor_view<8x64x256xf16, strides=[16384, 256, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> token
    return
  }
}
