cuda_tile.module @m {
  entry @rope_half_f16_wide(%arg0: tile<ptr<f16>>, %arg1: tile<ptr<f32>>, %arg2: tile<ptr<f32>>, %arg3: tile<i32>, %arg4: tile<ptr<f16>>) {
    %0 = make_token : token
    %1 = constant <i32: 0> : tile<i32>
    %2 = assume div_by<16>, %arg0 : tile<ptr<f16>>
    %3 = make_tensor_view %2, shape = [8, 64, 256], strides = [16384, 256, 1] : tensor_view<8x64x256xf16, strides=[16384, 256, 1]>
    %4 = make_partition_view %3 : partition_view<tile=(1x64x128), padding_value = zero, tensor_view<8x64x256xf16, strides=[16384, 256, 1]>, dim_map=[0, 1, 2]>
    %5, %6, %7 = get_tile_block_id : tile<i32>
    %8, %9, %10 = get_tile_block_id : tile<i32>
    %11, %12 = load_view_tko weak %4[%5, %9, %1] token=%0 : partition_view<tile=(1x64x128), padding_value = zero, tensor_view<8x64x256xf16, strides=[16384, 256, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> tile<1x64x128xf16>, token
    %13 = reshape %11 : tile<1x64x128xf16> -> tile<64x128xf16>
    %14 = ftof %13 rounding<nearest_even> : tile<64x128xf16> -> tile<64x128xf32>
    %15 = constant <i32: 1> : tile<i32>
    %16, %17 = load_view_tko weak %4[%5, %9, %15] token=%0 : partition_view<tile=(1x64x128), padding_value = zero, tensor_view<8x64x256xf16, strides=[16384, 256, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> tile<1x64x128xf16>, token
    %18 = reshape %16 : tile<1x64x128xf16> -> tile<64x128xf16>
    %19 = ftof %18 rounding<nearest_even> : tile<64x128xf16> -> tile<64x128xf32>
    %20 = constant <i32: 0> : tile<i32>
    %21 = assume div_by<16>, %arg1 : tile<ptr<f32>>
    %22 = offset %21, %20 : tile<ptr<f32>>, tile<i32> -> tile<ptr<f32>>
    %23 = make_tensor_view %22, shape = [256, 128], strides = [128, 1] : tensor_view<256x128xf32, strides=[128, 1]>
    %24 = make_strided_view %23 : strided_view<tile=(64x128), traversal_strides=[1, 128], padding_value = zero, tensor_view<256x128xf32, strides=[128, 1]>, dim_map=[0, 1]>
    %25, %26, %27 = get_tile_block_id : tile<i32>
    %28 = constant <i32: 64> : tile<i32>
    %29 = muli %26, %28 : tile<i32>
    %30 = addi %29, %arg3 : tile<i32>
    %31, %32 = load_view_tko weak %24[%30, %20] token=%0 : strided_view<tile=(64x128), traversal_strides=[1, 128], padding_value = zero, tensor_view<256x128xf32, strides=[128, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<64x128xf32>, token
    %33 = constant <i32: 0> : tile<i32>
    %34 = assume div_by<16>, %arg2 : tile<ptr<f32>>
    %35 = offset %34, %33 : tile<ptr<f32>>, tile<i32> -> tile<ptr<f32>>
    %36 = make_tensor_view %35, shape = [256, 128], strides = [128, 1] : tensor_view<256x128xf32, strides=[128, 1]>
    %37 = make_strided_view %36 : strided_view<tile=(64x128), traversal_strides=[1, 128], padding_value = zero, tensor_view<256x128xf32, strides=[128, 1]>, dim_map=[0, 1]>
    %38, %39, %40 = get_tile_block_id : tile<i32>
    %41 = constant <i32: 64> : tile<i32>
    %42 = muli %39, %41 : tile<i32>
    %43 = addi %42, %arg3 : tile<i32>
    %44, %45 = load_view_tko weak %37[%43, %33] token=%0 : strided_view<tile=(64x128), traversal_strides=[1, 128], padding_value = zero, tensor_view<256x128xf32, strides=[128, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<64x128xf32>, token
    %46 = mulf %14, %31 rounding<nearest_even> : tile<64x128xf32>
    %47 = mulf %19, %44 rounding<nearest_even> : tile<64x128xf32>
    %48 = subf %46, %47 rounding<nearest_even> : tile<64x128xf32>
    %49 = mulf %14, %44 rounding<nearest_even> : tile<64x128xf32>
    %50 = mulf %19, %31 rounding<nearest_even> : tile<64x128xf32>
    %51 = addf %49, %50 rounding<nearest_even> : tile<64x128xf32>
    %52 = ftof %48 rounding<nearest_even> : tile<64x128xf32> -> tile<64x128xf16>
    %53 = reshape %52 : tile<64x128xf16> -> tile<1x64x128xf16>
    %54 = assume div_by<16>, %arg4 : tile<ptr<f16>>
    %55 = make_tensor_view %54, shape = [8, 64, 256], strides = [16384, 256, 1] : tensor_view<8x64x256xf16, strides=[16384, 256, 1]>
    %56 = make_partition_view %55 : partition_view<tile=(1x64x128), padding_value = zero, tensor_view<8x64x256xf16, strides=[16384, 256, 1]>, dim_map=[0, 1, 2]>
    %57, %58, %59 = get_tile_block_id : tile<i32>
    %60 = constant <i32: 2> : tile<i32>
    %61 = muli %59, %60 : tile<i32>
    %62 = store_view_tko weak %53, %56[%5, %9, %61] token=%0 : tile<1x64x128xf16>, partition_view<tile=(1x64x128), padding_value = zero, tensor_view<8x64x256xf16, strides=[16384, 256, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> token
    %63 = ftof %51 rounding<nearest_even> : tile<64x128xf32> -> tile<64x128xf16>
    %64 = reshape %63 : tile<64x128xf16> -> tile<1x64x128xf16>
    %65 = constant <i32: 2> : tile<i32>
    %66 = muli %59, %65 : tile<i32>
    %67 = constant <i32: 1> : tile<i32>
    %68 = addi %66, %67 : tile<i32>
    %69 = store_view_tko weak %64, %56[%5, %9, %68] token=%62 : tile<1x64x128xf16>, partition_view<tile=(1x64x128), padding_value = zero, tensor_view<8x64x256xf16, strides=[16384, 256, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> token
    return
  }
}
